// SPDX-License-Identifier: GPL-3.0-only
#import "BFSeam.h"
#import "BFAudio.h"
#import <AVFoundation/AVFoundation.h>

#define PAD_S 0.5   // decoded around a stretched piece so the time-pitch has settled at its edges

static NSError *Err(NSString *what) {
	return [NSError errorWithDomain:@"BF" code:3 userInfo:@{ NSLocalizedDescriptionKey: what }];
}

// [t0, t1) of the file sped up by factor through a composition rendered with the spectral time-pitch
// (the algorithm AVPlayerItem uses with audioTimePitchAlgorithm = spectral). Returns frames from t0 on.
static NSData *Stretch(AVURLAsset *asset, double t0, double t1, double factor, NSError **error) {
	AVAssetTrack *src = [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
	if (!src) { if (error) *error = Err(@"no audio track"); return nil; }
	AVMutableComposition *comp = [AVMutableComposition composition];
	AVMutableCompositionTrack *track = [comp addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
	CMTimeRange range = CMTimeRangeMake(CMTimeMakeWithSeconds(t0, 44100), CMTimeMakeWithSeconds(t1 - t0, 44100));
	range = CMTimeRangeGetIntersection(range, src.timeRange);
	if (![track insertTimeRange:range ofTrack:src atTime:kCMTimeZero error:error]) return nil;
	CMTimeRange inserted = CMTimeRangeMake(kCMTimeZero, range.duration);
	[track scaleTimeRange:inserted toDuration:CMTimeMultiplyByFloat64(range.duration, 1.0 / factor)];
	NSError *e = nil;
	AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:comp error:&e];
	if (!reader) { if (error) *error = e; return nil; }
	NSDictionary *settings = @{
		AVFormatIDKey: @(kAudioFormatLinearPCM), AVSampleRateKey: @(BF_SEAM_SR), AVNumberOfChannelsKey: @2,
		AVLinearPCMBitDepthKey: @32, AVLinearPCMIsFloatKey: @YES, AVLinearPCMIsNonInterleaved: @NO, AVLinearPCMIsBigEndianKey: @NO,
	};
	AVAssetReaderAudioMixOutput *output = [AVAssetReaderAudioMixOutput assetReaderAudioMixOutputWithAudioTracks:@[track] audioSettings:settings];
	output.audioTimePitchAlgorithm = AVAudioTimePitchAlgorithmSpectral;
	[reader addOutput:output];
	if (![reader startReading]) { if (error) *error = reader.error; return nil; }
	NSMutableData *data = [NSMutableData data];
	CMSampleBufferRef buffer;
	while ((buffer = [output copyNextSampleBuffer])) {
		CMBlockBufferRef block = CMSampleBufferGetDataBuffer(buffer);
		size_t length = block ? CMBlockBufferGetDataLength(block) : 0;
		if (length) { size_t at = data.length; [data increaseLengthBy:length]; CMBlockBufferCopyDataBytes(block, 0, length, (char *)data.mutableBytes + at); }
		CFRelease(buffer);
	}
	if (reader.status != AVAssetReaderStatusCompleted) { if (error) *error = reader.error ?: Err(@"stretch failed"); return nil; }
	// the composition starts at the (clamped) range start, which may be after t0 when t0 < 0
	double lead = (CMTimeGetSeconds(range.start) - t0) / factor;
	if (lead > 0) {
		NSMutableData *padded = [NSMutableData dataWithLength:(NSUInteger)lround(lead * BF_SEAM_SR) * 2 * sizeof(float)];
		[padded appendData:data];
		return padded;
	}
	return data;
}

// One piece: length + XF frames of the incoming song from src0 on, at the piece's speed (zeros outside the file).
static BOOL RenderPiece(AVURLAsset *asset, NSURL *url, const bf_piece *pc, float *out, NSError **error) {
	long want = pc->length + BF_SEAM_XF;
	memset(out, 0, sizeof(float) * 2 * (size_t)want);
	NSData *pcm;
	double skip;   // seconds of the decoded data before src0 (on the output clock)
	if (pc->factor == 1.0) {
		double t0 = fmax(0, pc->src0);
		pcm = BFDecode(url, BF_SEAM_SR, 2, t0, (double)want / BF_SEAM_SR + 0.05, error);
		skip = pc->src0 - t0;   // negative: silence first
	} else {
		double t0 = pc->src0 - PAD_S, t1 = pc->src1 + PAD_S + (double)BF_SEAM_XF / BF_SEAM_SR * pc->factor;
		pcm = Stretch(asset, t0, t1, pc->factor, error);
		skip = PAD_S / pc->factor;
	}
	if (!pcm) return NO;
	const float *x = pcm.bytes;
	long have = (long)(pcm.length / (2 * sizeof(float))), off = lround(skip * BF_SEAM_SR);
	for (long i = 0; i < want; i++) {
		long k = i + off;
		if (k >= 0 && k < have) { out[2 * i] = x[2 * k]; out[2 * i + 1] = x[2 * k + 1]; }
	}
	return YES;
}

NSData *BFRenderSeam(NSURL *aURL, NSURL *bURL, const bf_plan *plan, const bf_song *a, const bf_song *b,
                      bf_seam *seam, double *peak, NSError **error) {
	if (bf_seam_layout(plan, a, b, seam) != 0 || seam->frames <= 0) { if (error) *error = Err(@"no seam layout"); return nil; }
	long n = seam->frames;
	// outgoing over the seam (zeros past its end)
	NSData *outgoingPCM = BFDecode(aURL, BF_SEAM_SR, 2, seam->start, seam->end - seam->start + 0.05, error);
	if (!outgoingPCM) return nil;
	NSMutableData *o = [NSMutableData dataWithLength:sizeof(float) * 2 * (size_t)n];
	memcpy(o.mutableBytes, outgoingPCM.bytes, MIN(o.length, outgoingPCM.length));
	outgoingPCM = nil;
	// incoming track
	AVURLAsset *bAsset = [AVURLAsset URLAssetWithURL:bURL options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @YES }];
	NSMutableArray<NSMutableData *> *parts = [NSMutableArray array];
	const float *ptrs[BF_SEAM_MAX_PIECES];
	for (int i = 0; i < seam->npieces; i++) {
		NSMutableData *d = [NSMutableData dataWithLength:sizeof(float) * 2 * (size_t)(seam->pieces[i].length + BF_SEAM_XF)];
		if (!RenderPiece(bAsset, bURL, &seam->pieces[i], d.mutableBytes, error)) return nil;
		[parts addObject:d];
		ptrs[i] = d.bytes;
	}
	NSMutableData *in = [NSMutableData dataWithLength:sizeof(float) * 2 * (size_t)n];
	bf_seam_join(seam, ptrs, in.mutableBytes);
	[parts removeAllObjects];
	NSMutableData *out = [NSMutableData dataWithLength:sizeof(float) * 2 * (size_t)n];
	if (bf_seam_mix(plan, a, b, seam, o.bytes, in.bytes, out.mutableBytes, peak) != 0) { if (error) *error = Err(@"mix failed"); return nil; }
	return out;
}

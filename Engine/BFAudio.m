// SPDX-License-Identifier: GPL-3.0-only
#import "BFAudio.h"
#import <AudioToolbox/AudioToolbox.h>

static NSError *Err(NSString *what) {
	return [NSError errorWithDomain:@"BF" code:1 userInfo:@{ NSLocalizedDescriptionKey: what }];
}

typedef struct { const float *data; UInt32 frames, channels; BOOL done; } Feed;

static OSStatus FeedInput(AudioConverterRef c, UInt32 *packets, AudioBufferList *list, AudioStreamPacketDescription **desc, void *info) {
	Feed *f = info;
	if (f->done) { *packets = 0; list->mBuffers[0].mDataByteSize = 0; return noErr; }
	f->done = YES;
	*packets = f->frames;
	list->mBuffers[0].mData = (void *)f->data;
	list->mBuffers[0].mDataByteSize = f->frames * 4 * f->channels;
	list->mBuffers[0].mNumberChannels = f->channels;
	return noErr;
}

static AudioStreamBasicDescription FloatFormat(double rate, UInt32 ch) {
	return (AudioStreamBasicDescription){ .mSampleRate = rate, .mFormatID = kAudioFormatLinearPCM,
		.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, .mBytesPerPacket = 4 * ch, .mFramesPerPacket = 1,
		.mBytesPerFrame = 4 * ch, .mChannelsPerFrame = ch, .mBitsPerChannel = 32 };
}

// Interleaved float32 from one rate to another, aligned with the input (the converter's own latency is primed away).
static NSData *Resample(NSData *in, UInt32 ch, double from, double to) {
	AudioStreamBasicDescription a = FloatFormat(from, ch), b = FloatFormat(to, ch);
	AudioConverterRef conv = NULL;
	if (AudioConverterNew(&a, &b, &conv) || !conv) return nil;
	UInt32 quality = kAudioConverterQuality_Max;
	AudioConverterSetProperty(conv, kAudioConverterSampleRateConverterQuality, sizeof quality, &quality);
	UInt32 frames = (UInt32)(in.length / (4 * ch)), outFrames = (UInt32)ceil(frames * to / from);
	NSMutableData *out = [NSMutableData dataWithLength:(outFrames + 16) * 4 * ch];
	Feed feed = { in.bytes, frames, ch, NO };
	UInt32 got = 0;
	while (got < outFrames) {
		UInt32 n = outFrames - got;
		AudioBufferList list = { .mNumberBuffers = 1, .mBuffers = { { ch, n * 4 * ch, (char *)out.mutableBytes + got * 4 * ch } } };
		OSStatus st = AudioConverterFillComplexBuffer(conv, FeedInput, &feed, &n, &list, NULL);
		got += n;
		if (st || n == 0) break;
	}
	AudioConverterDispose(conv);
	out.length = got * 4 * ch;
	return out;
}

// Decoded in this process with AudioToolbox. AVAssetReader decodes in mediaserverd with offline audio queues that
// attach to the output device for a moment, and anything playing at that moment (Music, the seam) stutters.
NSData *BFDecode(NSURL *url, double sampleRate, int channels, double start, double duration, NSError **error) {
	ExtAudioFileRef file = NULL;
	OSStatus st = ExtAudioFileOpenURL((__bridge CFURLRef)url, &file);
	if (st || !file) { if (error) *error = Err([NSString stringWithFormat:@"cannot open audio file (%d)", (int)st]); return nil; }
	AudioStreamBasicDescription src = {0};
	UInt32 size = sizeof src;
	st = ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileDataFormat, &size, &src);
	// Channels are converted here, not by the converter (2 -> 1 would keep the left channel only). A seek is exact
	// only without rate conversion, so a part of a file at another rate is read at its own rate and resampled after.
	UInt32 inCh = src.mChannelsPerFrame >= 2 ? 2 : 1;
	BOOL part = start > 0 || duration > 0, convertAfter = part && src.mSampleRate != sampleRate;
	double rate = convertAfter ? src.mSampleRate : sampleRate;
	double margin = convertAfter ? MIN(start, 0.1) : 0;   // lets the resampler settle before the part that is kept
	AudioStreamBasicDescription client = FloatFormat(rate, inCh);
	if (!st) st = ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat, sizeof client, &client);
	if (!st && src.mChannelsPerFrame > 2) {
		SInt32 map[2] = { 0, 1 };   // the first two channels
		AudioConverterRef conv = NULL;
		size = sizeof conv;
		if (!ExtAudioFileGetProperty(file, kExtAudioFileProperty_AudioConverter, &size, &conv) && conv)
			AudioConverterSetProperty(conv, kAudioConverterChannelMap, sizeof map, map);
	}
	if (!st && start > 0) st = ExtAudioFileSeek(file, (SInt64)llround((start - margin) * rate));
	if (st) { ExtAudioFileDispose(file); if (error) *error = Err([NSString stringWithFormat:@"cannot set up decoding (%d)", (int)st]); return nil; }
	SInt64 want = duration > 0 ? (SInt64)llround((duration + 2 * margin) * rate) : INT64_MAX;
	NSMutableData *in = [NSMutableData data];
	const UInt32 chunk = 16384;
	for (SInt64 got = 0; got < want; ) {
		UInt32 frames = (UInt32)MIN((SInt64)chunk, want - got);
		size_t at = in.length;
		[in increaseLengthBy:frames * 4 * inCh];
		AudioBufferList list = { .mNumberBuffers = 1, .mBuffers = { { inCh, frames * 4 * inCh, (char *)in.mutableBytes + at } } };
		st = ExtAudioFileRead(file, &frames, &list);
		in.length = at + frames * 4 * inCh;
		if (st || frames == 0) break;
		got += frames;
	}
	ExtAudioFileDispose(file);
	if (st) { if (error) *error = Err([NSString stringWithFormat:@"decode failed (%d)", (int)st]); return nil; }
	if (convertAfter) {
		in = (NSMutableData *)Resample(in, inCh, rate, sampleRate);
		if (!in) { if (error) *error = Err(@"resampling failed"); return nil; }
		size_t skip = (size_t)llround(margin * sampleRate), keep = duration > 0 ? (size_t)llround(duration * sampleRate) : SIZE_MAX;
		size_t n = in.length / (4 * inCh);
		skip = MIN(skip, n); keep = MIN(keep, n - skip);
		in = [[in subdataWithRange:NSMakeRange(skip * 4 * inCh, keep * 4 * inCh)] mutableCopy];
	}
	if ((int)inCh == channels) return in;
	size_t n = in.length / (4 * inCh);
	NSMutableData *out = [NSMutableData dataWithLength:n * 4 * channels];
	const float *s = in.bytes;
	float *d = out.mutableBytes;
	// the same levels AVAssetReader gave, which the model was checked with: stereo -> mono at -3 dB per channel
	if (channels == 1) for (size_t i = 0; i < n; i++) d[i] = (float)M_SQRT1_2 * (s[2 * i] + s[2 * i + 1]);
	else for (size_t i = 0; i < n; i++) d[2 * i] = d[2 * i + 1] = s[i];
	return out;
}

BOOL BFWriteWAV(NSURL *url, NSData *pcm, double sampleRate, int channels) {
	uint32_t bytes = (uint32_t)pcm.length, rate = (uint32_t)sampleRate;
	uint16_t block = (uint16_t)(channels * sizeof(float));
	NSMutableData *d = [NSMutableData dataWithCapacity:44 + bytes];
#define U32(v) do { uint32_t x_ = (v); [d appendBytes:&x_ length:4]; } while (0)
#define U16(v) do { uint16_t x_ = (v); [d appendBytes:&x_ length:2]; } while (0)
	[d appendBytes:"RIFF" length:4]; U32(36 + bytes); [d appendBytes:"WAVEfmt " length:8];
	U32(16); U16(3); U16((uint16_t)channels); U32(rate); U32(rate * block); U16(block); U16(32);
	[d appendBytes:"data" length:4]; U32(bytes);
#undef U32
#undef U16
	[d appendData:pcm];
	return [d writeToURL:url atomically:YES];
}

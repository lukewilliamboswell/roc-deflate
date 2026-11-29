app [target] {
	deflate: "../package/main.roc",
	star: platform "https://github.com/lukewilliamboswell/roc-star/releases/download/0.9.0-rc1/47WEERg4Tv2vSQ2YZhenqkxy2TEE38sJpfUkX1UgsRR8.tar.zst",
}

## Cost workloads for roc-star's `bench`: retired instructions, time, bytes
## allocated and peak live memory per stream, and how each grows with the
## size, attributed to the package's functions and lines.
##
## See "Measuring cost" in the README:
##
##     roc build --debug benchmark/workloads.roc --output=/tmp/deflate-bench-1
##     /tmp/deflate-bench-1 bench --agent --output=/tmp/deflate-bench

import deflate.Deflate
import star.Bench
import star.Star
import star.Target

## `n` bytes of word-based text from a fixed LCG, so every size compresses
## the way prose does and every run sees the same bytes.
text : U64 -> List(U8)
text = |n| {
	words = [
		"the", "quick", "brown", "fox", "jumps", "over", "lazy", "dog",
		"compression", "works", "best", "when", "text", "repeats", "itself",
		"in", "various", "ways", "and", "places", "throughout", "a",
		"document", "with", "some", "longer", "words", "appearing",
		"occasionally", "like", "internationalization", "server", "request",
		"response", "handler", "buffer", "stream", "packet", "header",
		"payload",
	].map(|w| w.to_utf8())
	var $out = List.with_capacity(n + 32)
	var $state = 42.U64
	while $out.len() < n {
		$state = ($state * 1103515245 + 12345).bitwise_and(0x7FFFFFFF)
		$out = $out.concat(words.get($state.shr_wrap(16) % 40) ?? []).append(' ')
	}
	List.sublist($out, { start: 0, len: n })
}

## `n` bytes from a xorshift generator: no repeats for a matchfinder to find,
## like the JPEG data a PDF embeds.
noise : U64 -> List(U8)
noise = |n| {
	var $out = List.with_capacity(n)
	var $state = 0x9E3779B97F4A7C15.U64
	while $out.len() < n {
		$state = $state.bitwise_xor($state.shl_wrap(13))
		$state = $state.bitwise_xor($state.shr_zf_wrap(7))
		$state = $state.bitwise_xor($state.shl_wrap(17))
		$out = $out.append($state.shr_zf_wrap(56).to_u8_wrap())
	}
	$out
}

## `count` separate short texts of 2 KB each, as a PDF writer compresses
## one content stream, font or image at a time.
streams : U64 -> List(List(U8))
streams = |count| {
	whole = text(count * 2048)
	var $out = List.with_capacity(count)
	var $i = 0
	while $i < count {
		$out = $out.append(List.sublist(whole, { start: $i * 2048, len: 2048 }))
		$i = $i + 1
	}
	$out
}

## Compress every stream on its own with `Deflate.compress`, which takes
## fresh matchfinder tables for each: per-stream fixed costs dominate here.
compress_each : List(List(U8)), Deflate.Level -> U64
compress_each = |inputs, level| {
	var $total = 0
	for input in inputs {
		$total = $total + Deflate.compress(input, level).len()
	}
	$total
}

## The same streams through one `Deflate.Compressor`, which allocates its
## tables once.
compress_reusing : List(List(U8)), Deflate.Level -> U64
compress_reusing = |inputs, level| {
	var $comp = Deflate.compressor(level)
	var $total = 0
	for input in inputs {
		done = Deflate.compress_with($comp, input)
		$comp = done.compressor
		$total = $total + done.output.len()
	}
	$total
}

## Level-six streams through the workspace for inputs up to 16 KiB.
compress_short_reusing : List(List(U8)) -> U64
compress_short_reusing = |inputs| {
	var $comp = Deflate.short_compressor()
	var $total = 0
	for input in inputs {
		done = Deflate.compress_short_into($comp, input, []) ?? crash "benchmark input exceeds the short-stream limit"
		$comp = done.compressor
		$total = $total + done.output.len()
	}
	$total
}

## The decompressed length, or a crash: a workload must not measure a failure.
inflate : List(U8) -> U64
inflate = |stream|
	match Deflate.decompress(stream, {}) {
		Ok(bytes) => bytes.len()
		Err(_) => crash "benchmark stream did not decompress"
	}

## Decompress every stream on its own, returning the bytes produced.
inflate_each : List(List(U8)) -> U64
inflate_each = |inputs| {
	var $total = 0
	for input in inputs {
		$total = $total + inflate(input)
	}
	$total
}

## The same streams through one `Deflate.Decoder`, which keeps its decode
## tables between them.
inflate_reusing : List(List(U8)) -> U64
inflate_reusing = |inputs| {
	var $dec = Deflate.decoder()
	var $total = 0
	for input in inputs {
		done = Deflate.decompress_with($dec, input, {})
		$dec = done.decoder
		$total = $total + match done.output {
			Ok(bytes) => bytes.len()
			Err(_) => crash "benchmark stream did not decompress"
		}
	}
	$total
}

stream_counts : List(U64)
stream_counts = [8, 16, 32, 64, 128]

# 4 KiB to 128 KiB, doubling: past the 32 KiB window, so the matchfinder
# slides, and past a block, so the block splitter runs.
byte_sizes : List(U64)
byte_sizes = [4096, 8192, 16384, 32768, 65536, 131072]

## One stream of growing text at a level, one workload per parser.
text_at : Str, Deflate.Level -> Target
text_at = |label, level|
	Bench.workload({
		name: "text, ${label}",
		cases: byte_sizes,
		setup: |n| text(n),
		run: |input| Deflate.compress(input, level).len(),
	})

target = Star.suite([
	Bench.workload({
		name: "many small streams, level 6",
		cases: stream_counts,
		setup: |count| streams(count),
		run: |inputs| compress_each(inputs, 6),
	}),
	Bench.workload({
		name: "many small streams, level 1",
		cases: stream_counts,
		setup: |count| streams(count),
		run: |inputs| compress_each(inputs, 1),
	}),
	Bench.workload({
		name: "many small streams, level 10",
		cases: stream_counts,
		setup: |count| streams(count),
		run: |inputs| compress_each(inputs, 10),
	}),
	Bench.workload({
		name: "many small streams, one compressor, level 6",
		cases: stream_counts,
		setup: |count| streams(count),
		run: |inputs| compress_reusing(inputs, 6),
	}),
	Bench.workload({
		name: "many small streams, short compressor, level 6",
		cases: stream_counts,
		setup: |count| streams(count),
		run: compress_short_reusing,
	}),
	text_at("level 1 (hash table)", 1),
	text_at("level 4 (greedy)", 4),
	text_at("level 6 (lazy)", 6),
	text_at("level 9 (lazy2)", 9),
	text_at("level 12 (near-optimal)", 12),
	Bench.workload({
		name: "noise, level 6",
		cases: byte_sizes,
		setup: |n| noise(n),
		run: |input| Deflate.compress(input, 6).len(),
	}),
	Bench.workload({
		name: "zeros, level 6",
		cases: byte_sizes,
		setup: |n| List.repeat(0, n),
		run: |input| Deflate.compress(input, 6).len(),
	}),
	Bench.workload({
		name: "decompress text",
		cases: byte_sizes,
		setup: |n| Deflate.compress(text(n), 6),
		run: |stream| inflate(stream),
	}),
	Bench.workload({
		name: "decompress many small streams",
		cases: stream_counts,
		setup: |count| streams(count).map(|s| Deflate.compress(s, 6)),
		run: |inputs| inflate_each(inputs),
	}),
	Bench.workload({
		name: "decompress many small streams, one decoder",
		cases: stream_counts,
		setup: |count| streams(count).map(|s| Deflate.compress(s, 6)),
		run: |inputs| inflate_reusing(inputs),
	}),
])

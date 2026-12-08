package main

import (
	"fmt"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

func TestConcatKeepsVideoAlignedWithSeparateAudio(t *testing.T) {
	ffmpeg, err := exec.LookPath("ffmpeg")
	if err != nil {
		t.Skip("ffmpeg is not installed")
	}
	dir := t.TempDir()
	run := func(args ...string) []byte {
		t.Helper()
		cmd := exec.Command(ffmpeg, args...)
		var diagnostics strings.Builder
		cmd.Stderr = &diagnostics
		output, err := cmd.Output()
		if err != nil {
			t.Fatalf("ffmpeg %v: %v: %s", args, err, diagnostics.String())
		}
		return output
	}
	write := func(path string, data []byte) {
		t.Helper()
		if err := os.WriteFile(path, data, 0600); err != nil {
			t.Fatal(err)
		}
	}

	source := filepath.Join(dir, "source.mp4")
	run("-v", "error", "-f", "lavfi", "-i", "testsrc2=s=160x90:r=25:d=18.4",
		"-f", "lavfi", "-i", "sine=r=48000:d=18.4",
		"-c:v", "libx264", "-g", "50", "-c:a", "aac", source)

	durations := []float64{6, 6, 6, 0.4}
	paths := make([]string, len(durations))
	for index, duration := range durations {
		request := encodeRequest{
			InputURL: source, Operation: "video", Codec: "h264", Width: 160,
			Preset: "veryfast", AudioBitrate: "128k", KeyframeIntervalSeconds: 2,
			StartSeconds: float64(index) * 6, DurationSeconds: duration,
		}
		paths[index] = filepath.Join(dir, fmt.Sprintf("chunk-%d.mp4", index))
		write(paths[index], run(videoFFmpegArgs(request, "cpu")...))
	}

	manifest := filepath.Join(dir, "input.ffconcat")
	write(manifest, []byte(concatManifest(paths, durations)))
	concatArgs := concatFFmpegArgs(concatRequest{InputDurationsSeconds: durations})
	for index, arg := range concatArgs {
		if arg == "-i" {
			concatArgs[index+1] = manifest
			break
		}
	}
	joined := filepath.Join(dir, "joined.mp4")
	write(joined, run(concatArgs...))
	run("-v", "error", "-xerror", "-i", joined, "-map", "0:v:0", "-map", "0:a:0", "-f", "null", "-")

	videoDir, audioDir := filepath.Join(dir, "video"), filepath.Join(dir, "audio")
	for _, path := range []string{videoDir, audioDir} {
		if err := os.Mkdir(path, 0700); err != nil {
			t.Fatal(err)
		}
	}
	run(hlsArgs(joined, videoDir)...)
	run(hlsAudioArgsWithReferer(source, audioDir, "", "", 2)...)
	video := playlistSegmentEnds(t, filepath.Join(videoDir, "playlist.m3u8"))
	audio := playlistSegmentEnds(t, filepath.Join(audioDir, "playlist.m3u8"))
	if len(video) != len(durations) || len(audio) != len(durations) {
		t.Fatalf("unexpected segment boundaries: video %v, audio %v", video, audio)
	}
	var expectedEnd float64
	for index, duration := range durations {
		expectedEnd += duration
		// AAC encoder delay and packet rounding can add a small fixed offset.
		// The separate tracks must stay within that tolerance at every cut.
		if math.Abs(video[index]-expectedEnd) > 0.05 || math.Abs(video[index]-audio[index]) > 0.05 {
			t.Errorf("segment %d ends at %.3fs for video and %.3fs for audio, want %.3fs", index, video[index], audio[index], expectedEnd)
		}
	}
}

func playlistSegmentEnds(t *testing.T, path string) []float64 {
	t.Helper()
	playlist, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var ends []float64
	var end float64
	for _, line := range strings.Split(string(playlist), "\n") {
		if value, ok := strings.CutPrefix(line, "#EXTINF:"); ok {
			seconds, err := strconv.ParseFloat(strings.TrimSuffix(value, ","), 64)
			if err != nil {
				t.Fatal(err)
			}
			end += seconds
			ends = append(ends, end)
		}
	}
	return ends
}

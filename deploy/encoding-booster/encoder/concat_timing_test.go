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
	run("-v", "error", "-f", "lavfi", "-i", "color=black:s=160x90:r=25:d=18.4",
		"-f", "lavfi", "-i", `aevalsrc=if(between(mod(t\,6)\,0.199\,0.319)\,0.7*sin(2*PI*440*t)\,0):s=48000:d=18.4`,
		"-vf", "drawbox=c=white:t=fill:enable='between(mod(t,6),0.199,0.319)'",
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
	markers := string(run("-v", "error", "-xerror", "-i", joined,
		"-map", "0:v:0", "-vf", "blackdetect=d=0.1,metadata=mode=print:key=lavfi.black_end:file=-",
		"-map", "0:a:0", "-af", "silencedetect=n=-26dB:d=0.1,ametadata=mode=print:key=lavfi.silence_end:file=-",
		"-f", "null", "-"))
	flashes := readTimes(t, markers, "lavfi.black_end=")
	beeps := readTimes(t, markers, "lavfi.silence_end=")
	if len(flashes) != len(durations) || len(beeps) != len(durations) {
		t.Fatalf("missing MP4 sync markers: flashes %v, beeps %v", flashes, beeps)
	}
	for index := range flashes {
		if math.Abs(flashes[index]-beeps[index]) > 0.01 {
			t.Errorf("MP4 marker %d: flash at %.3fs and beep at %.3fs", index, flashes[index], beeps[index])
		}
	}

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
		// Audio segment cuts are rounded to AAC packet boundaries.
		if math.Abs(video[index]-expectedEnd) > 0.001 || math.Abs(video[index]-audio[index]) > 0.05 {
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
	durations := readTimes(t, string(playlist), "#EXTINF:")
	var end float64
	for index, duration := range durations {
		end += duration
		durations[index] = end
	}
	return durations
}

func readTimes(t *testing.T, data, prefix string) []float64 {
	t.Helper()
	var times []float64
	for _, line := range strings.Split(data, "\n") {
		if value, ok := strings.CutPrefix(line, prefix); ok {
			seconds, err := strconv.ParseFloat(strings.TrimSuffix(value, ","), 64)
			if err != nil {
				t.Fatal(err)
			}
			times = append(times, seconds)
		}
	}
	return times
}

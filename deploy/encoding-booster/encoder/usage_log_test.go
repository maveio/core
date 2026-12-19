package main

import (
	"bytes"
	"log"
	"net/http"
	"net/http/httptest"
	"regexp"
	"testing"
	"time"
)

func captureLog(t *testing.T) *bytes.Buffer {
	t.Helper()
	buffer := &bytes.Buffer{}
	previousWriter, previousFlags := log.Writer(), log.Flags()
	log.SetOutput(buffer)
	log.SetFlags(0)
	t.Cleanup(func() {
		log.SetOutput(previousWriter)
		log.SetFlags(previousFlags)
	})
	return buffer
}

func TestUsageLogReportsRouteStatusAndTimings(t *testing.T) {
	logged := captureLog(t)
	handler := withUsageLog("encode", "instance-1", time.Now().Add(-2*time.Second), func(writer http.ResponseWriter, request *http.Request) {
		writer.WriteHeader(http.StatusTooManyRequests)
		_, _ = writer.Write([]byte("busy"))
	})

	response := httptest.NewRecorder()
	handler.ServeHTTP(response, httptest.NewRequest(http.MethodPost, "/encode?source=https://private.example/video.mp4", nil))

	if response.Code != http.StatusTooManyRequests || response.Body.String() != "busy" {
		t.Fatalf("response was changed: %d %q", response.Code, response.Body.String())
	}

	pattern := regexp.MustCompile(`^booster-usage instance=instance-1 route=encode status=429 elapsed_ms=\d+ uptime_ms=(\d{4,}) child_peak_memory_mb=\d+\n$`)
	if !pattern.MatchString(logged.String()) {
		t.Fatalf("unexpected usage line: %q", logged.String())
	}
	if bytes.Contains(logged.Bytes(), []byte("private.example")) {
		t.Fatalf("usage line leaked request details: %q", logged.String())
	}
}

func TestUsageLogDefaultsToOKAndKeepsStreaming(t *testing.T) {
	logged := captureLog(t)
	flushed := false
	handler := withUsageLog("package-hls", "instance-2", time.Now(), func(writer http.ResponseWriter, request *http.Request) {
		flusher, ok := writer.(http.Flusher)
		if !ok {
			t.Fatal("wrapped writer no longer supports streaming")
		}
		_, _ = writer.Write([]byte("{}\n"))
		flusher.Flush()
		flushed = true
	})

	response := httptest.NewRecorder()
	handler.ServeHTTP(response, httptest.NewRequest(http.MethodPost, "/package-hls", nil))

	if !flushed || !response.Flushed {
		t.Fatal("expected the response to be flushed through the wrapper")
	}
	if !bytes.Contains(logged.Bytes(), []byte("route=package-hls status=200 ")) {
		t.Fatalf("unexpected usage line: %q", logged.String())
	}
}

func TestUsageLogIsWrittenWhenHandlerPanics(t *testing.T) {
	logged := captureLog(t)
	handler := withUsageLog("concat", "instance-3", time.Now(), func(http.ResponseWriter, *http.Request) {
		panic("boom")
	})

	func() {
		defer func() { _ = recover() }()
		handler.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest(http.MethodPost, "/concat", nil))
	}()

	if !bytes.Contains(logged.Bytes(), []byte("route=concat ")) {
		t.Fatalf("expected a usage line after a panic: %q", logged.String())
	}
}

package main

import (
	"context"
	"log"
	"net/http"
	"os"
	"runtime"
	"sync/atomic"
	"syscall"
	"time"
)

// usageWriter records the status of a response without hiding the streaming
// behaviour that the progress protocol relies on.
type usageWriter struct {
	http.ResponseWriter
	status int
}

func (writer *usageWriter) WriteHeader(status int) {
	if writer.status == 0 {
		writer.status = status
	}
	writer.ResponseWriter.WriteHeader(status)
}

func (writer *usageWriter) Write(data []byte) (int, error) {
	if writer.status == 0 {
		writer.status = http.StatusOK
	}
	return writer.ResponseWriter.Write(data)
}

func (writer *usageWriter) Flush() {
	if flusher, ok := writer.ResponseWriter.(http.Flusher); ok {
		flusher.Flush()
	}
}

func (writer *usageWriter) Unwrap() http.ResponseWriter {
	return writer.ResponseWriter
}

type usageKey struct{}

// Each request may run several media commands. Keep the highest individual
// peak, including failed commands, without mixing concurrent requests.
type requestUsage struct {
	peakMB atomic.Int64
}

func (usage *requestUsage) record(state *os.ProcessState) {
	if usage == nil || state == nil {
		return
	}
	stats, ok := state.SysUsage().(*syscall.Rusage)
	if !ok || stats == nil {
		return
	}
	// Linux reports KiB, Darwin reports bytes.
	mb := int64(stats.Maxrss) / 1024
	if runtime.GOOS == "darwin" {
		mb /= 1024
	}
	for previous := usage.peakMB.Load(); mb > previous; previous = usage.peakMB.Load() {
		if usage.peakMB.CompareAndSwap(previous, mb) {
			break
		}
	}
}

// withUsageLog writes one line per finished request. Serverless capacity is
// billed for as long as an instance runs, so operators need to see what each
// instance spent its time on and how much memory media processing required.
// The line carries no URLs, object keys or request parameters.
func withUsageLog(route string, instanceID string, bootedAt time.Time, next http.HandlerFunc) http.HandlerFunc {
	return func(writer http.ResponseWriter, request *http.Request) {
		startedAt := time.Now()
		recorder := &usageWriter{ResponseWriter: writer}
		usage := &requestUsage{}

		defer func() {
			status := recorder.status
			if status == 0 {
				status = http.StatusOK
			}
			log.Printf(
				"booster-usage instance=%s route=%s status=%d elapsed_ms=%d uptime_ms=%d child_peak_memory_mb=%d",
				instanceID,
				route,
				status,
				time.Since(startedAt).Milliseconds(),
				time.Since(bootedAt).Milliseconds(),
				usage.peakMB.Load(),
			)
		}()

		next(recorder, request.WithContext(context.WithValue(request.Context(), usageKey{}, usage)))
	}
}

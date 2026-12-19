package main

import (
	"log"
	"net/http"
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

// childPeakMemoryMB is the largest resident set of any media process this
// instance has finished so far. The kernel only reports a running maximum, so
// a request that raises it is the one that needed that much memory.
func childPeakMemoryMB() int64 {
	var usage syscall.Rusage
	if err := syscall.Getrusage(syscall.RUSAGE_CHILDREN, &usage); err != nil {
		return 0
	}
	return int64(usage.Maxrss) / 1024
}

// withUsageLog writes one line per finished request. Serverless capacity is
// billed for as long as an instance runs, so operators need to see what each
// instance spent its time on and how much memory media processing required.
// The line carries no URLs, object keys or request parameters.
func withUsageLog(route string, instanceID string, bootedAt time.Time, next http.HandlerFunc) http.HandlerFunc {
	return func(writer http.ResponseWriter, request *http.Request) {
		startedAt := time.Now()
		recorder := &usageWriter{ResponseWriter: writer}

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
				childPeakMemoryMB(),
			)
		}()

		next(recorder, request)
	}
}

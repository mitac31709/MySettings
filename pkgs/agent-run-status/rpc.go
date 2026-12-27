package main

import (
	"crypto/rand"
	"encoding/json"
	"fmt"
	"strings"
)

const (
	supportedT3Version    = "0.1.x"
	orchestrationProtocol = "2"
	shellMethod           = "orchestration.subscribeShell"
	threadMethod          = "orchestration.subscribeThread"
	dispatchMethod        = "orchestration.dispatchCommand"
)

func versionSupported(version string) bool {
	if version == "" {
		return true
	}
	return strings.HasPrefix(version, "0.1.")
}

func encodeRequest(id, tag string, payload any) string {
	b, _ := json.Marshal(map[string]any{
		"_tag":    "Request",
		"id":      id,
		"tag":     tag,
		"payload": payload,
		"headers": []any{},
	})
	return string(b)
}

func encodeAck(requestID string) string {
	b, _ := json.Marshal(map[string]any{
		"_tag":      "Ack",
		"requestId": requestID,
	})
	return string(b)
}

func encodeInterrupt(requestID string) string {
	b, _ := json.Marshal(map[string]any{
		"_tag":      "Interrupt",
		"requestId": requestID,
	})
	return string(b)
}

type rpcFrame struct {
	Type      string
	RequestID string
	Values    []map[string]any
	Exit      map[string]any
	Raw       map[string]any
}

func stringifyID(v any) string {
	switch x := v.(type) {
	case string:
		return x
	case float64:
		return fmt.Sprintf("%.0f", x)
	case json.Number:
		return x.String()
	default:
		if v == nil {
			return ""
		}
		return fmt.Sprint(v)
	}
}

func decodeIncoming(data []byte) ([]rpcFrame, error) {
	trimmed := strings.TrimSpace(string(data))
	if trimmed == "" {
		return nil, nil
	}
	var parsed any
	if err := json.Unmarshal([]byte(trimmed), &parsed); err != nil {
		return nil, err
	}
	var messages []any
	if arr, ok := parsed.([]any); ok {
		messages = arr
	} else {
		messages = []any{parsed}
	}

	var frames []rpcFrame
	for _, item := range messages {
		raw, ok := item.(map[string]any)
		if !ok || raw == nil {
			continue
		}
		tag, _ := raw["_tag"].(string)
		switch tag {
		case "Chunk":
			var vals []map[string]any
			if arr, ok := raw["values"].([]any); ok {
				for _, v := range arr {
					if m, ok := v.(map[string]any); ok {
						vals = append(vals, m)
					}
				}
			}
			frames = append(frames, rpcFrame{
				Type:      "chunk",
				RequestID: stringifyID(raw["requestId"]),
				Values:    vals,
				Raw:       raw,
			})
		case "Exit":
			exitObj, _ := raw["exit"].(map[string]any)
			frames = append(frames, rpcFrame{
				Type:      "exit",
				RequestID: stringifyID(raw["requestId"]),
				Exit:      exitObj,
				Raw:       raw,
			})
		case "Pong", "Defect", "ClientProtocolError":
			frames = append(frames, rpcFrame{
				Type: tag,
				Raw:  raw,
			})
		}
	}
	return frames, nil
}

func exitError(exit map[string]any) string {
	if exit == nil {
		return ""
	}
	if tag, _ := exit["_tag"].(string); tag == "Success" {
		return ""
	}
	target := any(exit)
	if cause, ok := exit["cause"]; ok && cause != nil {
		target = cause
	}
	b, err := json.Marshal(target)
	if err != nil {
		return "command failed"
	}
	return string(b)
}

func randomUUID() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.Sprintf("%08x-%04x-%04x-%04x-%012x",
		b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

func commandID() string {
	return "colorshell-" + randomUUID()
}

func approvalCommand(threadID, requestID, decision string) map[string]any {
	return map[string]any{
		"type":      "runtime-request.respond",
		"commandId": commandID(),
		"threadId":  threadID,
		"requestId": requestID,
		"decision":  decision,
	}
}

func interruptCommand(threadID, runID string) map[string]any {
	return map[string]any{
		"type":      "run.interrupt",
		"commandId": commandID(),
		"threadId":  threadID,
		"runId":     runID,
	}
}

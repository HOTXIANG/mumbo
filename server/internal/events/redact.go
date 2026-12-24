package events

import (
	"fmt"
	"maps"
	"reflect"
	"regexp"
	"strings"
)

// RedactedValue is the placeholder used to replace sensitive values in events
// and audit logs.
const RedactedValue = "[REDACTED]"

const maxRedactDepth = 16

var (
	jwtPattern         = regexp.MustCompile(`eyJ[A-Za-z0-9_-]*\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+`)
	bearerPattern      = regexp.MustCompile(`(?i)\bbearer\s+[A-Za-z0-9._~+/=-]{4,}`)
	mumboSecretPattern = regexp.MustCompile(`\bmb[sri]_[A-Za-z0-9_-]{16,}`)

	sensitiveKeyTokens = []string{
		"secret",
		"token",
		"password",
		"passwd",
		"passphrase",
		"invite_code",
		"invitecode",
		"invite-code",
		"invite_secret",
		"invitesecret",
		"invite-secret",
		"code_hash",
		"codehash",
		"code-hash",
		"authorization",
		"cookie",
		"jwt",
		"api_key",
		"apikey",
		"api-key",
		"access_key",
		"accesskey",
		"access-key",
		"stream_key",
		"streamkey",
		"stream-key",
		"private_key",
		"privatekey",
		"private-key",
		"credential",
		"csrf",
	}
)

// IsSensitiveKey reports whether a map key name indicates a secret, credential,
// session token, cookie, or API key that must always be redacted.
func IsSensitiveKey(key string) bool {
	lower := strings.ToLower(strings.TrimSpace(key))
	if lower == "" {
		return false
	}
	for _, marker := range sensitiveKeyTokens {
		if strings.Contains(lower, marker) {
			return true
		}
	}
	return false
}

// RedactString masks JWT-shaped substrings, Bearer token values, and opaque
// Mumbo auth/invite secret prefixes inside s.
func RedactString(s string) string {
	if s == "" {
		return s
	}
	if strings.Contains(s, "eyJ") && strings.Contains(s, ".") {
		s = jwtPattern.ReplaceAllString(s, RedactedValue)
	}
	if strings.Contains(strings.ToLower(s), "bearer ") {
		s = bearerPattern.ReplaceAllString(s, "Bearer "+RedactedValue)
	}
	if strings.Contains(s, "mb") && strings.Contains(s, "_") {
		s = mumboSecretPattern.ReplaceAllString(s, RedactedValue)
	}
	return s
}

// RedactMap returns a recursively cloned and redacted copy of m.
func RedactMap(m map[string]any) map[string]any {
	if len(m) == 0 {
		return nil
	}
	return redactMapDepth(m, 0)
}

func redactMapDepth(m map[string]any, depth int) map[string]any {
	if depth > maxRedactDepth {
		return map[string]any{"_redacted": RedactedValue}
	}
	out := make(map[string]any, len(m))
	for k, v := range m {
		if IsSensitiveKey(k) {
			out[k] = RedactedValue
			continue
		}
		out[k] = redactValueDepth(v, depth+1)
	}
	return out
}

// RedactValue recursively redacts sensitive keys and secret-shaped strings in
// nested maps, slices, arrays, and strings.
func RedactValue(v any) any {
	return redactValueDepth(v, 0)
}

func redactValueDepth(v any, depth int) any {
	if v == nil {
		return nil
	}
	if depth > maxRedactDepth {
		return RedactedValue
	}

	switch val := v.(type) {
	case string:
		return RedactString(val)
	case map[string]any:
		if val == nil {
			return nil
		}
		return redactMapDepth(val, depth)
	case map[string]string:
		if val == nil {
			return nil
		}
		out := make(map[string]string, len(val))
		for k, s := range val {
			if IsSensitiveKey(k) {
				out[k] = RedactedValue
			} else {
				out[k] = RedactString(s)
			}
		}
		return out
	case []any:
		if val == nil {
			return nil
		}
		out := make([]any, len(val))
		for i, item := range val {
			out[i] = redactValueDepth(item, depth+1)
		}
		return out
	case []string:
		if val == nil {
			return nil
		}
		out := make([]string, len(val))
		for i, s := range val {
			out[i] = RedactString(s)
		}
		return out
	case []map[string]any:
		if val == nil {
			return nil
		}
		out := make([]map[string]any, len(val))
		for i, item := range val {
			if item == nil {
				continue
			}
			out[i] = redactMapDepth(item, depth+1)
		}
		return out
	case error:
		return RedactString(val.Error())
	case bool,
		int, int8, int16, int32, int64,
		uint, uint8, uint16, uint32, uint64, uintptr,
		float32, float64:
		return val
	}

	rv := reflect.ValueOf(v)
	switch rv.Kind() {
	case reflect.String:
		return RedactString(rv.String())
	case reflect.Pointer:
		if rv.IsNil() {
			return nil
		}
		if s, ok := v.(fmt.Stringer); ok {
			return RedactString(s.String())
		}
		return redactValueDepth(rv.Elem().Interface(), depth+1)
	case reflect.Slice, reflect.Array:
		if rv.Kind() == reflect.Slice && rv.IsNil() {
			return nil
		}
		out := make([]any, rv.Len())
		for i := range rv.Len() {
			out[i] = redactValueDepth(rv.Index(i).Interface(), depth+1)
		}
		return out
	case reflect.Map:
		if rv.IsNil() {
			return nil
		}
		out := make(map[string]any, rv.Len())
		iter := rv.MapRange()
		for iter.Next() {
			key := fmt.Sprint(iter.Key().Interface())
			if IsSensitiveKey(key) {
				out[key] = RedactedValue
			} else {
				out[key] = redactValueDepth(iter.Value().Interface(), depth+1)
			}
		}
		return out
	case reflect.Struct:
		if s, ok := v.(fmt.Stringer); ok {
			return RedactString(s.String())
		}
		rt := rv.Type()
		out := make(map[string]any, rt.NumField())
		for i := range rt.NumField() {
			field := rt.Field(i)
			if !field.IsExported() {
				continue
			}
			key := field.Name
			if tag := field.Tag.Get("json"); tag != "" {
				parts := strings.Split(tag, ",")
				if parts[0] == "-" {
					continue
				}
				if parts[0] != "" {
					key = parts[0]
				}
			}
			if IsSensitiveKey(key) {
				out[key] = RedactedValue
			} else {
				out[key] = redactValueDepth(rv.Field(i).Interface(), depth+1)
			}
		}
		return out
	default:
		return v
	}
}

// CloneMap returns a deep copy of m for common map and slice types.
func CloneMap(m map[string]any) map[string]any {
	if len(m) == 0 {
		return nil
	}
	return cloneMapDepth(m, 0)
}

func cloneMapDepth(m map[string]any, depth int) map[string]any {
	if depth > maxRedactDepth {
		return maps.Clone(m)
	}
	out := make(map[string]any, len(m))
	for k, v := range m {
		out[k] = cloneValueDepth(v, depth+1)
	}
	return out
}

func cloneValueDepth(v any, depth int) any {
	if v == nil || depth > maxRedactDepth {
		return v
	}
	switch val := v.(type) {
	case map[string]any:
		if val == nil {
			return nil
		}
		return cloneMapDepth(val, depth)
	case map[string]string:
		if val == nil {
			return nil
		}
		return maps.Clone(val)
	case []any:
		if val == nil {
			return nil
		}
		out := make([]any, len(val))
		for i, item := range val {
			out[i] = cloneValueDepth(item, depth+1)
		}
		return out
	case []string:
		if val == nil {
			return nil
		}
		out := make([]string, len(val))
		copy(out, val)
		return out
	case []map[string]any:
		if val == nil {
			return nil
		}
		out := make([]map[string]any, len(val))
		for i, item := range val {
			if item == nil {
				continue
			}
			out[i] = cloneMapDepth(item, depth+1)
		}
		return out
	default:
		return v
	}
}

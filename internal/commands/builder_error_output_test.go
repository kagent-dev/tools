package commands

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"testing"
	"unicode/utf8"

	"github.com/kagent-dev/tools/internal/cmd"
	toolerrors "github.com/kagent-dev/tools/internal/errors"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

type errorOutputExecutor struct {
	output []byte
	err    error
}

func (e errorOutputExecutor) Exec(context.Context, string, ...string) ([]byte, error) {
	return e.output, e.err
}

func TestErrorWithOutput(t *testing.T) {
	original := errors.New("exit status 1")

	t.Run("includes trimmed output across tools and cache modes", func(t *testing.T) {
		ctx := cmd.WithShellExecutor(context.Background(), errorOutputExecutor{
			output: []byte(" \nerror: container prometheus is not valid for pod\n"),
			err:    original,
		})
		for _, command := range []string{"kubectl", "helm", "istioctl", "cilium", "other"} {
			for _, cached := range []bool{false, true} {
				t.Run(fmt.Sprintf("%s/cached=%t", command, cached), func(t *testing.T) {
					cb := NewCommandBuilder(command).WithArgs("logs").WithCache(cached)
					_, err := cb.Execute(ctx)
					require.Error(t, err)
					var toolErr *toolerrors.ToolError
					require.ErrorAs(t, err, &toolErr)
					require.ErrorIs(t, toolErr.Cause, original)
					assert.Equal(t, "exit status 1: error: container prometheus is not valid for pod", toolErr.Cause.Error())
					assert.Contains(t, err.Error(), "container prometheus is not valid for pod")
				})
			}
		}
	})

	t.Run("empty output keeps original error", func(t *testing.T) {
		cb := KubectlBuilder()
		for _, output := range [][]byte{nil, {}, []byte(" \n\t ")} {
			assert.True(t, cb.errorWithOutput(original, output) == original)
		}
	})

	t.Run("replaces invalid UTF-8", func(t *testing.T) {
		err := KubectlBuilder().errorWithOutput(original, []byte{'b', 0xff, 'd'})
		assert.Equal(t, "exit status 1: b\uFFFDd", err.Error())
	})

	t.Run("truncates on rune boundary", func(t *testing.T) {
		cb := KubectlBuilder()
		exact := strings.Repeat("a", maxErrorOutputBytes)
		assert.Equal(t, "exit status 1: "+exact, cb.errorWithOutput(original, []byte(exact)).Error())

		ascii := strings.Repeat("a", maxErrorOutputBytes+10)
		assert.Equal(t, "exit status 1: "+exact+"... (truncated)", cb.errorWithOutput(original, []byte(ascii)).Error())

		prefix := strings.Repeat("a", maxErrorOutputBytes-1)
		err := cb.errorWithOutput(original, []byte(prefix+"€tail"))
		assert.Equal(t, "exit status 1: "+prefix+"... (truncated)", err.Error())
		assert.True(t, utf8.ValidString(err.Error()))
	})

	t.Run("redacts shared credential patterns before truncating", func(t *testing.T) {
		cb := KubectlBuilder()
		err := cb.errorWithOutput(original, []byte("failed: --token fake-token password=fake-password Bearer fake-bearer"))
		assert.Equal(t, "exit status 1: failed: --token <REDACTED> password=<REDACTED> Bearer <REDACTED>", err.Error())

		prefix := strings.Repeat("a", maxErrorOutputBytes-len(" password=")-4)
		err = cb.errorWithOutput(original, []byte(prefix+" password=fake-password"))
		assert.Equal(t, "exit status 1: "+prefix+" password=<RED... (truncated)", err.Error())
		assert.NotContains(t, err.Error(), "fake")
	})

	t.Run("redacts token before truncating", func(t *testing.T) {
		token := "test-secret-token"
		cb := KubectlBuilder().WithToken(token)
		err := cb.errorWithOutput(original, []byte("denied for "+token+"; retry "+token))
		assert.Equal(t, "exit status 1: denied for <REDACTED>; retry <REDACTED>", err.Error())

		prefix := strings.Repeat("a", maxErrorOutputBytes-5)
		err = cb.errorWithOutput(original, []byte(prefix+token))
		assert.NotContains(t, err.Error(), "test-")
		assert.Equal(t, "exit status 1: "+prefix+"<REDA... (truncated)", err.Error())
	})
}

func TestExecuteIncludesRealStderr(t *testing.T) {
	cb := NewCommandBuilder("/bin/sh").WithArgs("-c", "echo 'container is not valid' >&2; exit 1")
	_, err := cb.Execute(context.Background())
	require.Error(t, err)
	assert.Contains(t, err.Error(), "exit status 1: container is not valid")
}

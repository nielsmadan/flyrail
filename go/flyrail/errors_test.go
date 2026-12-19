package flyrail

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"syscall"
	"testing"

	"github.com/nielsmadan/flyrail/go/flyrail/store"
	"github.com/nielsmadan/flyrail/go/internal/native"
)

func TestParseErrorCodeAcceptsWireSpellings(t *testing.T) {
	for _, code := range []ErrorCode{CodeBusy, CodeConflict, CodeModified, CodeUpdateRequired, CodeUnsupported,
		CodeIOError, CodeUnsafePath, CodeInvalidState, CodeConcurrentChange, CodeRecoveryNeeded} {
		parsed, err := ParseErrorCode(string(code))
		if err != nil || parsed != code {
			t.Errorf("ParseErrorCode(%q) = %q, %v", code, parsed, err)
		}
	}
	_, err := ParseErrorCode("io-error")
	var invalid *ValueError
	if !errors.As(err, &invalid) || invalid.Message != "'io-error' is not a valid ErrorCode" {
		t.Fatalf("ParseErrorCode(io-error) = %v", err)
	}
}

func TestTargetErrorUnwrapsErrnoAndCause(t *testing.T) {
	failure := newTargetError(CodeBusy, "state store lock is busy: x", "/tmp/x", syscall.EAGAIN, context.Canceled)
	if failure.Error() != "state store lock is busy: x" {
		t.Errorf("Error() = %q", failure.Error())
	}
	if !errors.Is(failure, syscall.EAGAIN) || !errors.Is(failure, context.Canceled) {
		t.Errorf("errors.Is does not reach the errno and cause of %v", failure)
	}
	plain := &TargetError{Code: CodeConflict, Message: "conflict"}
	if len(plain.Unwrap()) != 0 {
		t.Errorf("Unwrap() = %v, want none", plain.Unwrap())
	}
	var absent *TargetError
	if absent.Error() != "" || absent.Unwrap() != nil {
		t.Errorf("nil *TargetError = %q, %v", absent.Error(), absent.Unwrap())
	}
}

func TestBundleAndAuthorityErrorsUnwrapTheirCause(t *testing.T) {
	cause := &fs.PathError{Op: "open", Path: "/x", Err: syscall.ENOENT}
	bundle := &BundleError{Message: "[Errno 2] No such file or directory: '/x'", Err: cause}
	if !errors.Is(bundle, syscall.ENOENT) || bundle.Error() != bundle.Message {
		t.Errorf("BundleError = %v", bundle)
	}
	authority := &AuthorityError{Message: "destination is a symbolic link", Path: "/x", Err: ErrUnsafePath}
	if !errors.Is(authority, ErrUnsafePath) || authority.Error() != authority.Message {
		t.Errorf("AuthorityError = %v", authority)
	}
	invalid := &AuthorityError{Message: "bad", Err: newValueError("bad")}
	if _, ok := errors.AsType[*ValueError](invalid); !ok {
		t.Errorf("AuthorityError does not unwrap to *ValueError")
	}
}

type snapshotHostWrapper struct{ wrapped error }

func (*snapshotHostWrapper) Error() string { return "host wrapper" }

func (e *snapshotHostWrapper) Unwrap() error { return e.wrapped }

func TestErrorCauseCopiesSharedBranchesAndKeepsOpaqueWrappers(t *testing.T) {
	shared := store.NewBusyError("fixture lock", context.Canceled)
	path := &fs.PathError{Op: "read", Path: "state", Err: shared}
	host := errors.New("host diagnostic")
	opaque := &snapshotHostWrapper{wrapped: shared}
	formatted := fmt.Errorf("detail: %w and %w", path, syscall.EIO)
	joined := errors.Join(formatted, shared, shared, opaque, host)
	root := &BundleError{Message: "bundle", Err: &AuthorityError{Message: "authority", Err: joined}}
	snapshot := copyErrorCause(root)
	second := copyErrorCause(snapshot)
	for _, copied := range []error{snapshot, second} {
		layout, ok := errors.AsType[multiUnwrapper](copied)
		if !ok || len(layout.Unwrap()) != 5 || !errors.Is(copied, host) || !errors.Is(copied, syscall.EIO) ||
			!errors.Is(copied, store.ErrBusy) || !errors.Is(copied, context.Canceled) {
			t.Fatalf("copied diagnostic graph: %v", copied)
		}
		children := layout.Unwrap()
		cause, busyOK := errors.AsType[*store.BusyError](children[0])
		firstAlias, _ := errors.AsType[*store.BusyError](children[1])
		secondAlias, _ := errors.AsType[*store.BusyError](children[2])
		wrapper, wrapperOK := errors.AsType[*snapshotHostWrapper](children[3])
		if !busyOK || cause.Name != "fixture lock" || firstAlias != cause || secondAlias != cause ||
			!wrapperOK || wrapper != opaque || !errors.Is(children[4], host) {
			t.Fatalf("copied branches: %v", children)
		}
		opaqueCause, _ := errors.AsType[*store.BusyError](wrapper)
		if opaqueCause != shared {
			t.Fatalf("opaque cause: %v", opaqueCause)
		}
		authority, ok := errors.AsType[*AuthorityError](copied)
		if !ok || authority.Err.Error() != joined.Error() || children[0].Error() != formatted.Error() {
			t.Fatalf("copied wrapper text: %v", copied)
		}
		cause.Name = "caller annotation"
		if children[0].Error() != formatted.Error() || authority.Err.Error() == joined.Error() {
			t.Fatalf("formatted or dynamic joined text after annotation: %v", authority.Err)
		}
	}
	if shared.Name != "fixture lock" {
		t.Fatalf("original busy diagnostic: %v", shared)
	}
}

func TestErrorCauseCopiesNilWrappedValueAndTerminatesCycles(t *testing.T) {
	var absent error
	wrapped := fmt.Errorf("detail: %w", absent)
	if copied := copyErrorCause(wrapped); copied.Error() != wrapped.Error() || errors.Unwrap(copied) != nil {
		t.Fatalf("copy of nil wrap: %v", copied)
	}
	cycle := &BundleError{Message: "cycle"}
	cycle.Err = cycle
	if copied := copyErrorCause(cycle); copied.Error() != cycle.Error() || errors.Unwrap(copied) != nil {
		t.Fatalf("copy of cyclic diagnostic: %v", copied)
	}
	joined := errors.Join(cycle, syscall.EIO)
	layout, ok := errors.AsType[multiUnwrapper](joined)
	if !ok {
		t.Fatal("errors.Join lacks multi-error unwrap")
	}
	layout.Unwrap()[0] = joined
	if copied := copyErrorCause(joined); !errors.Is(copied, syscall.EIO) || copied.Error() != syscall.EIO.Error() {
		t.Fatalf("copy of cyclic join: %v", copied)
	}
}

func TestNativeFailuresMapToOneTargetErrorCodeTable(t *testing.T) {
	cases := map[*native.Error]ErrorCode{
		{Kind: native.KindInvalid}:                    CodeInvalidState,
		{Kind: native.KindUnsafe}:                     CodeUnsafePath,
		{Kind: native.KindUnsupported}:                CodeUnsupported,
		{Kind: native.KindIO, Errno: syscall.EACCES}:  CodeIOError,
		{Kind: native.KindIO}:                         CodeIOError,
		{Kind: native.KindIO, Errno: syscall.ENOTSUP}: CodeUnsupported,
		{Kind: native.KindIO, Errno: syscall.ENOSYS}:  CodeUnsupported,
		{Kind: native.KindIO, Errno: syscall.EXDEV}:   CodeUnsupported,
		{Kind: native.KindIO, Errno: syscall.EINVAL}:  CodeUnsupported,
	}
	for failure, want := range cases {
		if got := nativeFailure(failure).Code; got != want {
			t.Errorf("nativeFailure(%+v) code = %s, want %s", failure, got, want)
		}
		if failure.Kind == native.KindIO {
			if got := ioFailure(failure.Errno, "/fixture").Code; failure.Errno != 0 && got != want {
				t.Errorf("ioFailure(%d) code = %s, want %s", failure.Errno, got, want)
			}
		}
	}
}

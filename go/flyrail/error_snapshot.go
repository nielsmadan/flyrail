package flyrail

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"reflect"
	"slices"
	"strings"

	"github.com/nielsmadan/flyrail/go/flyrail/store"
)

var (
	fmtWrappedErrorType = reflect.TypeOf(fmt.Errorf("%w", errors.ErrUnsupported))
	fmtMultiErrorType   = reflect.TypeOf(fmt.Errorf("%w %w", errors.ErrUnsupported, errors.ErrUnsupported))
	joinedErrorType     = reflect.TypeOf(errors.Join(errors.ErrUnsupported))
)

type wrappedCause struct {
	message  string
	cause    error
	original error
}

func (e *wrappedCause) Error() string { return e.message }
func (e *wrappedCause) Unwrap() error { return e.cause }

// Is matches the identity of the original standard wrapper.
func (e *wrappedCause) Is(target error) bool { return target == e.original }

type multiCause struct {
	message  *string
	causes   []error
	original error
}

type multiUnwrapper interface {
	error
	Unwrap() []error
}

func (e *multiCause) Error() string {
	if e.message != nil {
		return *e.message
	}
	if len(e.causes) == 1 {
		return e.causes[0].Error()
	}
	var joined strings.Builder
	for i, cause := range e.causes {
		if i > 0 {
			joined.WriteByte('\n')
		}
		joined.WriteString(cause.Error())
	}
	return joined.String()
}

func (e *multiCause) Unwrap() []error { return e.causes }

// Is matches the identity of the original standard wrapper.
func (e *multiCause) Is(target error) bool { return target == e.original }

func copyTargetError(failed *TargetError) *TargetError {
	copied := copyErrorValue(failed)
	if copied != nil {
		copied.cause = copyErrorCause(copied.cause)
	}
	return copied
}

func copyErrorValue[T any](value *T) *T {
	if value == nil {
		return nil
	}
	copied := *value
	return &copied
}

type errorCopy struct {
	children []error
	build    func([]error) error
}

type errorCopyFrame struct {
	source error
	plan   errorCopy
	ready  []error
}

func copyErrorCause(cause error) error {
	plan := planErrorCopy(cause)
	if plan.build == nil {
		return cause
	}
	// A nil memo entry cuts a cycle when a wrapper is revisited on the stack.
	memo := map[error]error{cause: nil}
	stack := []errorCopyFrame{{source: cause, plan: plan}}
	for len(stack) > 0 {
		frame := &stack[len(stack)-1]
		if len(frame.ready) == len(frame.plan.children) {
			copied := frame.plan.build(frame.ready)
			memo[frame.source] = copied
			stack = stack[:len(stack)-1]
			if len(stack) > 0 {
				parent := &stack[len(stack)-1]
				parent.ready = append(parent.ready, copied)
			}
			continue
		}
		child := frame.plan.children[len(frame.ready)]
		childPlan := planErrorCopy(child)
		if childPlan.build == nil {
			frame.ready = append(frame.ready, child)
		} else if copied, seen := memo[child]; seen {
			frame.ready = append(frame.ready, copied)
		} else {
			memo[child] = nil
			stack = append(stack, errorCopyFrame{source: child, plan: childPlan})
		}
	}
	return memo[cause]
}

func planErrorCopy(cause error) errorCopy {
	// Inspect each concrete wrapper to preserve the surrounding error chain.
	switch detail := any(cause).(type) {
	case *TargetError:
		if copied := copyErrorValue(detail); copied != nil {
			return rebindErrorCause(copied, &copied.cause)
		}
	case *ValueError:
		return copyErrorLeaf(copyErrorValue(detail))
	case *BundleError:
		if copied := copyErrorValue(detail); copied != nil {
			return rebindErrorCause(copied, &copied.Err)
		}
	case *AuthorityError:
		if copied := copyErrorValue(detail); copied != nil {
			return rebindErrorCause(copied, &copied.Err)
		}
	case *store.BusyError:
		if detail != nil {
			return errorCopy{[]error{detail.Unwrap()}, func(inner []error) error {
				return store.NewBusyError(detail.Name, inner[0])
			}}
		}
	case *store.KeyError:
		return copyErrorLeaf(copyErrorValue(detail))
	case *store.IOError:
		return copyErrorLeaf(copyErrorValue(detail))
	case *fs.PathError:
		if copied := copyErrorValue(detail); copied != nil {
			return rebindErrorCause(copied, &copied.Err)
		}
	case *os.LinkError:
		if copied := copyErrorValue(detail); copied != nil {
			return rebindErrorCause(copied, &copied.Err)
		}
	case *os.SyscallError:
		if copied := copyErrorValue(detail); copied != nil {
			return rebindErrorCause(copied, &copied.Err)
		}
	case *wrappedCause:
		if copied := copyErrorValue(detail); copied != nil {
			return rebindErrorCause(copied, &copied.cause)
		}
	case *multiCause:
		if detail != nil {
			return copyMultiCause(detail.message, detail.causes, detail.original)
		}
	default:
		return planStandardErrorCopy(cause)
	}
	return errorCopy{}
}

func planStandardErrorCopy(cause error) errorCopy {
	switch reflect.TypeOf(cause) {
	case fmtWrappedErrorType:
		copied := &wrappedCause{message: cause.Error(), cause: errors.Unwrap(cause), original: cause}
		return rebindErrorCause(copied, &copied.cause)
	case fmtMultiErrorType:
		message := cause.Error()
		return copyMultiCause(&message, any(cause).(multiUnwrapper).Unwrap(), cause)
	case joinedErrorType:
		return copyMultiCause(nil, any(cause).(multiUnwrapper).Unwrap(), cause)
	}
	return errorCopy{}
}

func rebindErrorCause(wrapper error, cause *error) errorCopy {
	return errorCopy{[]error{*cause}, func(inner []error) error {
		*cause = inner[0]
		return wrapper
	}}
}

func copyErrorLeaf(copied error) errorCopy {
	return errorCopy{build: func([]error) error { return copied }}
}

func copyMultiCause(message *string, children []error, original error) errorCopy {
	return errorCopy{children, func(copied []error) error {
		return &multiCause{message: message, original: original, causes: slices.DeleteFunc(copied, func(cause error) bool { return cause == nil })}
	}}
}

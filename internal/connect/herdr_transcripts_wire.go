package connect

import (
	"strings"

	"github.com/insightflo/peers-bridge/internal/connect/transcripts"
)

type transcriptsAdapter struct {
	inner *transcripts.Tracker
}

// NewDefaultHerdrTranscriptTracker returns the default pure-Go structured CLI
// transcript tracker backed by internal/connect/transcripts.
func NewDefaultHerdrTranscriptTracker() HerdrTranscriptTracker {
	return &transcriptsAdapter{inner: transcripts.NewTracker()}
}

func (a *transcriptsAdapter) tracker() *transcripts.Tracker {
	if a != nil && a.inner != nil {
		return a.inner
	}
	return transcripts.NewTracker()
}

func toTranscriptsCursor(cursor any) transcripts.Cursor {
	switch c := cursor.(type) {
	case transcripts.Cursor:
		return c
	case *transcripts.Cursor:
		if c != nil {
			return *c
		}
	}
	return transcripts.Cursor{}
}

func (a *transcriptsAdapter) SnapshotCursor(cliHint, cwd, conversationID string) any {
	return a.tracker().SnapshotCursor(cliHint, cwd, conversationID)
}

func (a *transcriptsAdapter) Poll(cursor any, promptMarker string) HerdrTranscriptState {
	st := a.tracker().Poll(toTranscriptsCursor(cursor), promptMarker)
	return HerdrTranscriptState{
		Found:             st.Found,
		IsWorking:         st.IsWorking,
		LiveStatus:        st.LiveStatus,
		FinalReply:        st.FinalReply,
		LocalUserInput:    st.LocalUserInput,
		NextCursor:        st.NextCursor,
		FinalEventID:      st.FinalEventID,
		LastUserPrompt:    st.LastUserPrompt,
		TurnStarted:       st.TurnStarted,
		SawUserInput:      st.SawUserInput,
		SawLocalUserInput: st.SawLocalUserInput,
		UserInputCount:    st.UserInputCount,
		Provider:          st.NextCursor.CLI,
		NextCursorPath:    st.NextCursor.Path,
	}
}

func (a *transcriptsAdapter) AdvanceCursor(cursor any, st HerdrTranscriptState) any {
	tState := transcripts.State{
		Found:             st.Found,
		IsWorking:         st.IsWorking,
		LiveStatus:        st.LiveStatus,
		FinalReply:        st.FinalReply,
		LocalUserInput:    st.LocalUserInput,
		NextCursor:        toTranscriptsCursor(st.NextCursor),
		FinalEventID:      st.FinalEventID,
		LastUserPrompt:    st.LastUserPrompt,
		TurnStarted:       st.TurnStarted,
		SawUserInput:      st.SawUserInput,
		SawLocalUserInput: st.SawLocalUserInput,
		UserInputCount:    st.UserInputCount,
	}
	return a.tracker().AdvanceCursor(toTranscriptsCursor(cursor), tState)
}

// PinCursorPath returns a copy of cursor pinned to path without advancing its
// event offsets. herdr.go uses this through an optional interface so a live
// turn that initially resolved lazily can still arm a file-pinned background
// watch without allowing later polls to drift to another transcript.
func (a *transcriptsAdapter) PinCursorPath(cursor any, path string) any {
	path = strings.TrimSpace(path)
	if path == "" {
		return cursor
	}
	cur := toTranscriptsCursor(cursor)
	if cur.Path == "" {
		cur.Path = path
	}
	return cur
}

// HerdrTranscriptCursorPath exposes the pinned transcript path from an opaque
// tracker cursor without requiring herdr.go to import the concrete transcripts
// package. Optional tracker-specific cursors can participate by implementing
// CursorPath() string.
func HerdrTranscriptCursorPath(cursor any) string {
	if cursor == nil {
		return ""
	}
	if withPath, ok := cursor.(interface{ CursorPath() string }); ok {
		return strings.TrimSpace(withPath.CursorPath())
	}
	switch c := cursor.(type) {
	case transcripts.Cursor:
		return strings.TrimSpace(c.Path)
	case *transcripts.Cursor:
		if c != nil {
			return strings.TrimSpace(c.Path)
		}
	}
	return ""
}

// HerdrTranscriptCursorCLI exposes the normalized CLI kind from an opaque
// tracker cursor without requiring herdr.go to import transcripts.
func HerdrTranscriptCursorCLI(cursor any) string {
	if cursor == nil {
		return ""
	}
	if withCLI, ok := cursor.(interface{ CursorCLI() string }); ok {
		return strings.TrimSpace(withCLI.CursorCLI())
	}
	switch c := cursor.(type) {
	case transcripts.Cursor:
		return strings.TrimSpace(c.CLI)
	case *transcripts.Cursor:
		if c != nil {
			return strings.TrimSpace(c.CLI)
		}
	}
	return ""
}

// WireHerdrTranscriptDefaults populates HerdrAgent's transcript tracker and
// TUI refinement/activity hooks with the default pure-Go implementations from
// internal/connect/transcripts, preserving any custom hooks already set.
func WireHerdrTranscriptDefaults(ag *HerdrAgent) {
	if ag == nil {
		return
	}
	if ag.Transcripts == nil {
		ag.Transcripts = NewDefaultHerdrTranscriptTracker()
	}
	if ag.ReplyRefiner == nil {
		ag.ReplyRefiner = transcripts.ExtractRefinedHcReply
	}
	if ag.ScreenActivityFn == nil {
		ag.ScreenActivityFn = transcripts.ScreenHasForegroundActivity
	}
	if ag.LiveStatusFn == nil {
		ag.LiveStatusFn = transcripts.ExtractHcLiveStatus
	}
}

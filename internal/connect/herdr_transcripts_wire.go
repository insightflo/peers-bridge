package connect

import "github.com/insightflo/peers-bridge/internal/connect/transcripts"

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
		Found:          st.Found,
		IsWorking:      st.IsWorking,
		LiveStatus:     st.LiveStatus,
		FinalReply:     st.FinalReply,
		LocalUserInput: st.LocalUserInput,
		NextCursor:     st.NextCursor,
	}
}

func (a *transcriptsAdapter) AdvanceCursor(cursor any, st HerdrTranscriptState) any {
	tState := transcripts.State{
		Found:          st.Found,
		IsWorking:      st.IsWorking,
		LiveStatus:     st.LiveStatus,
		FinalReply:     st.FinalReply,
		LocalUserInput: st.LocalUserInput,
		NextCursor:     toTranscriptsCursor(st.NextCursor),
	}
	return a.tracker().AdvanceCursor(toTranscriptsCursor(cursor), tState)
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

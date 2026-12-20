package fita

// The "cohort" rule: only the api knows who is in each cohort, and the SDK asks it (POST /v1/flags). The question
// does not hold the app: it runs on the side, and until the answer arrives the flag decides without the cohort (the
// rule does not match).

import (
	"encoding/json"
	"sync"
	"time"
)

const (
	cohortTTL         = 60 * time.Second // how long an answer is valid
	maxCohortAnswers  = 10000
	maxCohortRequests = 100 // questions at the same time
)

// cohortAnswers keeps the api's answer for each user.
type cohortAnswers struct {
	mu      sync.Mutex
	answers map[string]cohortAnswer
	pending map[string]bool
}

type cohortAnswer struct {
	at    time.Time
	flags map[string]any
}

// decide answers with the api's last answer, even an expired one, and asks again once it has expired. false: the
// api has not said anything about this user yet. Without cfg (the client is closed), it does not ask.
func (a *cohortAnswers) decide(cfg *config, flag, context map[string]any) (decision, bool) {
	id, _ := context["id"].(string)
	if id == "" {
		return decision{}, false
	}
	answer, ask := a.lookup(id, cfg != nil)
	if ask {
		body, _ := dumps(map[string]any{"env": cfg.env, "context": context})
		go a.fetch(cfg, id, body)
	}
	key, _ := flag["key"].(string)
	chosen, _ := answer.flags[key].(map[string]any)
	variant, ok := chosen["variant"].(string)
	if !ok {
		return decision{}, false
	}
	value, _ := chosen["value"].(string)
	return decision{Variant: variant, Value: value}, true
}

// lookup returns what is known about the user, and whether it is time to ask (and marks the question as asked).
// mayAsk false: only what is known.
func (a *cohortAnswers) lookup(id string, mayAsk bool) (answer cohortAnswer, ask bool) {
	a.mu.Lock()
	defer a.mu.Unlock()
	answer, has := a.answers[id]
	if fresh := has && time.Since(answer.at) < cohortTTL; !mayAsk || fresh || a.pending[id] || len(a.pending) >= maxCohortRequests {
		return answer, false
	}
	if a.pending == nil {
		a.pending = map[string]bool{}
	}
	a.pending[id] = true
	return answer, true
}

// fetch asks the question. One that fails is not stored: the next lookup asks again.
func (a *cohortAnswers) fetch(cfg *config, id string, body []byte) {
	defer func() {
		_ = recover()
		a.mu.Lock()
		delete(a.pending, id)
		a.mu.Unlock()
	}()
	headers := map[string]string{
		"authorization": cfg.key.bearer(),
		"content-type":  "application/json",
		"user-agent":    userAgent,
	}
	status, raw, err := httpPostJSON(cfg.host+"/v1/flags", headers, body)
	if err != nil || status < 200 || status >= 300 {
		return
	}
	var parsed map[string]any
	if json.Unmarshal(raw, &parsed) != nil {
		return
	}
	flags, _ := parsed["flags"].(map[string]any)
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.answers == nil || len(a.answers) > maxCohortAnswers {
		a.answers = map[string]cohortAnswer{}
	}
	a.answers[id] = cohortAnswer{at: time.Now(), flags: flags}
}

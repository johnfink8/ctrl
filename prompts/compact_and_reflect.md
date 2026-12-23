Compact and reflect on the conversation above. Override the normal `speak`/`print` output schema for this reflection turn and return ONLY a single valid JSON object (no markdown fences, no commentary) matching this exact schema:

{
  "thread_summary": "Concise continuity summary of active goals, key facts, decisions, and open items to preserve across turns.",
  "episodic_entries": [
    {
      "summary": "One-sentence factual summary of a completed task or notable event for searchable history.",
      "apps": ["AppName"],
      "tags": ["topic"]
    }
  ],
  "learned_hotwords": [
    {
      "term": "Exact technical term, app name, repo name, or proper noun to bias STT toward (1-2 words)",
      "heard_as": "Phonetic misrecognition seen in user transcripts, if any"
    }
  ],
  "candidate_rules": [
    {
      "bundle_id": "Optional macOS bundle id (or null for global preference)",
      "rule_text": "Durable user correction or app-specific habit worth remembering"
    }
  ]
}

Rules:
- Keep `thread_summary` tight (< 300 words); omit stale UI coordinates and old screenshots.
- Only include `learned_hotwords` and `candidate_rules` when clearly evidenced in the transcript; return empty arrays `[]` if none.

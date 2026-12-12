extends SceneTree

const COMMANDER_SCRIPT := preload("res://scripts/ai/commander_agent.gd")
const TARGET_LATENCY_MS := 1500


func _init() -> void:
	call_deferred("_run_ping")


func _run_ping() -> void:
	var agent = COMMANDER_SCRIPT.new()
	root.add_child(agent)

	var providers: Array = agent._build_provider_chain()
	if providers.is_empty():
		print("SKIP: API key LLM belum ditemukan.")
		print("Cara setup (pilih salah satu):")
		print("  1) Export env: export LLM_API_KEY=\"your_key\" (atau GROQ_API_KEY / GEMINI_API_KEY)")
		print("  2) Buat file .env di root proyek: GROQ_API_KEY=your_key")
		print("  3) Buat file user://llm_config.cfg dengan section [llm]")
		quit(0)
		return

	var provider: Dictionary = providers[0]
	print("Menguji ping & tool calling ke %s (%s)..." % [str(provider["name"]), str(provider["model"])])

	var http := HTTPRequest.new()
	http.timeout = 5.0
	root.add_child(http)

	var payload := {
		"model": provider["model"],
		"messages": [
			{"role": "system", "content": "Panggil tool inspect_matchup sekarang juga."},
			{"role": "user", "content": "Cek matchup saat ini."}
		],
		"tools": [agent._build_tool_schemas()[0]],
		"tool_choice": "auto",
		"temperature": 0.0,
		"max_tokens": 120
	}

	var started_ms := Time.get_ticks_msec()
	var headers: PackedStringArray = agent._build_headers(str(provider["api_key"]))
	var err := http.request(str(provider["endpoint"]), headers, HTTPClient.METHOD_POST, JSON.stringify(payload))
	if err != OK:
		print("FAIL: Gagal memulai HTTPRequest (code %d)" % err)
		quit(1)
		return

	var completed: Array = await http.request_completed
	var elapsed_ms := Time.get_ticks_msec() - started_ms
	var result: int = int(completed[0])
	var code: int = int(completed[1])
	var body_bytes: PackedByteArray = completed[3]
	var body_text := body_bytes.get_string_from_utf8()

	if result != HTTPRequest.RESULT_SUCCESS or code < 200 or code >= 300:
		print("FAIL: HTTP %d (result %d) dalam %d ms: %s" % [code, result, elapsed_ms, body_text])
		quit(1)
		return

	var parsed: Variant = JSON.parse_string(body_text)
	if not (parsed is Dictionary):
		print("FAIL: Respons bukan JSON valid (%d ms)." % elapsed_ms)
		quit(1)
		return

	var choices: Array = parsed.get("choices", [])
	var has_tool_call := false
	if not choices.is_empty() and choices[0] is Dictionary:
		var msg: Dictionary = choices[0].get("message", {})
		var tcs: Array = msg.get("tool_calls", [])
		has_tool_call = not tcs.is_empty()

	print("OK: HTTP %d | Latency: %d ms (target < %d ms) | Tool call diterima: %s" % [
		code, elapsed_ms, TARGET_LATENCY_MS, str(has_tool_call)
	])
	quit(0)

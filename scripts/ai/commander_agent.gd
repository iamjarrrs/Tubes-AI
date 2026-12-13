extends Node

## Strategic LLM Commander Agent (Pre-Arena Planning & Post-Battle Reflection).
## Implements a bounded multi-turn tool-calling loop with 2 CP budget guardrails,
## self-correction via tool error feedback, endpoint failover, and safe fallback.

signal command_ready(taunt: String)

const MAX_CP := 2
const MAX_TURNS := 4
const REQUEST_TIMEOUT := 5.0
const MIN_PRIOR := 0.1
const MAX_PRIOR := 0.95
const DEFAULT_TAUNT := "Pasukan siap di posisi. Hadapi aku di arena!"
const CONFIG_PATH := "user://llm_config.cfg"
const ENV_PATH := "res://.env"
const MEMORY_SCRIPT_PATH := "res://scripts/ai/commander_memory.gd"

const GROQ_ENDPOINT := "https://api.groq.com/openai/v1/chat/completions"
const GROQ_DEFAULT_MODEL := "openai/gpt-oss-120b"
const GEMINI_ENDPOINT := "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions"
const GEMINI_DEFAULT_MODEL := "gemini-3.5-flash-lite"

const VALID_BUFF_TYPES: Array[String] = ["ATTACK", "DEFEND", "HEAL"]
const TOOL_COSTS := {
	"inspect_matchup": 0,
	"read_episodic_memory": 0,
	"set_mdp_prior": 1,
	"mutate_arena_buff": 2,
	"publish_command": 0
}

var debug_logs: Dictionary = {
	"cot": [],
	"tools": [],
	"guardrail": []
}

var _http_plan: HTTPRequest
var _http_reflect: HTTPRequest
var _session_timer: Timer

var _is_planning := false
var _used_cp := 0
var _turn_count := 0
var _conversation_history: Array = []
var _provider_index := 0
var _active_providers: Array = []
var _reflect_providers: Array = []
var _reflect_provider_index := 0
var _pending_reflect_payload: Dictionary = {}
var _pending_mode := "" # "plan" or "reflect"

# Optional test hooks for deterministic headless testing
var _game_state_override = null
var _memory_override = null
var _mock_transport: Callable = Callable()


func _ready() -> void:
	_ensure_http_nodes()


func _ensure_http_nodes() -> void:
	if _http_plan == null:
		_http_plan = HTTPRequest.new()
		_http_plan.timeout = REQUEST_TIMEOUT
		_http_plan.request_completed.connect(_on_plan_request_completed)
		add_child(_http_plan)
	if _http_reflect == null:
		_http_reflect = HTTPRequest.new()
		_http_reflect.timeout = REQUEST_TIMEOUT
		_http_reflect.request_completed.connect(_on_reflect_request_completed)
		add_child(_http_reflect)
	if _session_timer == null:
		_session_timer = Timer.new()
		_session_timer.one_shot = true
		_session_timer.wait_time = REQUEST_TIMEOUT
		_session_timer.timeout.connect(_on_session_timeout)
		add_child(_session_timer)


## Starts the asynchronous pre-arena Commander planning session.
func plan_pre_arena() -> void:
	_ensure_http_nodes()
	_reset_session_state()
	_is_planning = true
	_pending_mode = "plan"

	_active_providers = _build_provider_chain()
	if _active_providers.is_empty() and not _mock_transport.is_valid():
		_log_guardrail("FALLBACK: API key LLM belum dikonfigurasi.")
		_fallback_to_default()
		return

	_conversation_history = [
		{"role": "system", "content": _build_system_prompt()},
		{"role": "user", "content": "Layar Versus Preview baru dibuka. Analisis matchup dan memori, atur strategi dalam batas 2 CP, lalu akhiri dengan publish_command."}
	]

	if _session_timer != null and _session_timer.is_inside_tree():
		_session_timer.start(REQUEST_TIMEOUT)

	_dispatch_next_plan_turn()


## Triggers a single-turn asynchronous post-battle reflection to episodic memory.
func generate_reflection(match_summary: Dictionary) -> void:
	_ensure_http_nodes()
	_reflect_providers = _build_provider_chain()
	_reflect_provider_index = 0
	if _reflect_providers.is_empty() and not _mock_transport.is_valid():
		return

	_pending_reflect_payload = {
		"model": _reflect_providers[0]["model"] if not _reflect_providers.is_empty() else GEMINI_DEFAULT_MODEL,
		"messages": [
			{
				"role": "system",
				"content": "Kamu adalah asisten refleksi taktis game RPG. Tulis TEPAT 1 kalimat pelajaran singkat (maksimal 25 kata) dalam Bahasa Indonesia berdasarkan hasil pertarungan agar NPC bisa beradaptasi di ronde berikutnya."
			},
			{
				"role": "user",
				"content": "Ringkasan pertarungan: " + JSON.stringify(match_summary)
			}
		],
		"temperature": 0.3,
		"max_tokens": 100
	}

	if _mock_transport.is_valid():
		var mock_res: Dictionary = _mock_transport.call("reflect", _pending_reflect_payload)
		_handle_reflection_response(int(mock_res.get("code", 200)), mock_res.get("body", {}))
		return

	_dispatch_reflection_request()


func _dispatch_reflection_request() -> void:
	if _reflect_provider_index >= _reflect_providers.size():
		return
	var provider: Dictionary = _reflect_providers[_reflect_provider_index]
	_pending_reflect_payload["model"] = str(provider["model"])
	var headers := _build_headers(str(provider["api_key"]))
	var err := _http_reflect.request(str(provider["endpoint"]), headers, HTTPClient.METHOD_POST, JSON.stringify(_pending_reflect_payload))
	if err != OK:
		_reflect_provider_index += 1
		_dispatch_reflection_request()


func _reset_session_state() -> void:
	_used_cp = 0
	_turn_count = 0
	_provider_index = 0
	_conversation_history.clear()
	debug_logs = {
		"cot": [],
		"tools": [],
		"guardrail": []
	}
	var gs = _get_game_state()
	if gs != null and "commander_overrides" in gs:
		gs.commander_overrides = {}


func _dispatch_next_plan_turn() -> void:
	if not _is_planning:
		return

	if _turn_count >= MAX_TURNS:
		_log_guardrail("FALLBACK: Melebihi batas %d turn tanpa publish_command." % MAX_TURNS)
		_fallback_to_default()
		return

	_turn_count += 1
	var provider: Dictionary = _active_providers[_provider_index] if _provider_index < _active_providers.size() else {"endpoint": "", "model": GROQ_DEFAULT_MODEL, "api_key": ""}

	var payload := {
		"model": provider["model"],
		"messages": _conversation_history,
		"tools": _build_tool_schemas(),
		"tool_choice": "auto",
		"temperature": 0.2,
		"max_tokens": 400
	}

	if _mock_transport.is_valid():
		var mock_res: Dictionary = _mock_transport.call("plan", payload)
		_handle_plan_http_result(
			int(mock_res.get("result", HTTPRequest.RESULT_SUCCESS)),
			int(mock_res.get("code", 200)),
			mock_res.get("body", {})
		)
		return

	_http_plan.cancel_request()
	var headers := _build_headers(str(provider["api_key"]))
	var err := _http_plan.request(str(provider["endpoint"]), headers, HTTPClient.METHOD_POST, JSON.stringify(payload))
	if err != OK:
		_try_failover_or_fallback("HTTPRequest error code %d" % err)


func _on_plan_request_completed(result: int, response_code: int, _headers: PackedStringArray, body: PackedByteArray) -> void:
	if not _is_planning:
		return
	var parsed: Variant = null
	if body.size() > 0:
		parsed = JSON.parse_string(body.get_string_from_utf8())
	var body_dict: Dictionary = parsed if parsed is Dictionary else {}
	_handle_plan_http_result(result, response_code, body_dict)


func _handle_plan_http_result(result: int, response_code: int, body_dict: Dictionary) -> void:
	if not _is_planning:
		return

	if result != HTTPRequest.RESULT_SUCCESS or response_code < 200 or response_code >= 300:
		_try_failover_or_fallback("HTTP %d (result %d)" % [response_code, result])
		return

	var choices: Array = body_dict.get("choices", [])
	if choices.is_empty() or not (choices[0] is Dictionary):
		_try_failover_or_fallback("Respons LLM tidak memiliki choices")
		return

	var message: Dictionary = choices[0].get("message", {})
	_conversation_history.append(message)

	var content_text := str(message.get("content", "")).strip_edges()
	var reasoning_text := str(message.get("reasoning", message.get("reasoning_content", ""))).strip_edges()
	if not reasoning_text.is_empty():
		content_text = (content_text + "\n" + reasoning_text).strip_edges()
	# Simpan teks assistant jika tersedia; alasan per-tool diambil dari field schema `thought` di bawah.
	if not content_text.is_empty():
		debug_logs["cot"].append("Turn %d: %s" % [_turn_count, content_text])

	var tool_calls: Array = message.get("tool_calls", [])
	if tool_calls.is_empty():
		_log_guardrail("Turn %d: LLM tidak memanggil tool, meminta publish_command." % _turn_count)
		_conversation_history.append({
			"role": "user",
			"content": "Panggil tool yang tersedia dan akhiri dengan publish_command(taunt)."
		})
		_dispatch_next_plan_turn()
		return

	for tc_variant in tool_calls:
		if not (tc_variant is Dictionary):
			continue
		var tc: Dictionary = tc_variant
		var tc_id := str(tc.get("id", "call_%d" % _turn_count))
		var func_obj: Dictionary = tc.get("function", {})
		var tool_name := str(func_obj.get("name", ""))
		var raw_args = func_obj.get("arguments", "{}")
		var args_value: Variant = _parse_tool_args(raw_args)

		var tool_outcome := _execute_tool_with_guardrail(tool_name, args_value)
		_conversation_history.append({
			"role": "tool",
			"tool_call_id": tc_id,
			"name": tool_name,
			"content": str(tool_outcome["message"])
		})

		if bool(tool_outcome.get("published", false)):
			_finish_planning(str(tool_outcome.get("taunt", DEFAULT_TAUNT)))
			return

	_dispatch_next_plan_turn()


func _execute_tool_with_guardrail(tool_name: String, raw_args: Variant) -> Dictionary:
	if not TOOL_COSTS.has(tool_name):
		return _tool_error(tool_name, {}, "schema_validation", "Tool '%s' tidak dikenal." % tool_name)

	var args: Dictionary = raw_args if raw_args is Dictionary else {}
	var schema_error := _validate_tool_arguments(tool_name, raw_args)
	if not schema_error.is_empty():
		return _tool_error(tool_name, args, "schema_validation", schema_error)
	# Catat rationale hanya setelah schema valid, tetapi sebelum guardrail CP atau aksi berjalan.
	var thought := str(args["thought"]).strip_edges()
	debug_logs["cot"].append("Turn %d | %s: %s" % [_turn_count, tool_name, thought])

	var cost := int(TOOL_COSTS[tool_name])
	if _used_cp + cost > MAX_CP:
		var budget_err := "CP budget exceeded (%d/%d) saat memanggil %s (butuh %d CP). Pilih aksi lain dalam sisa %d CP atau panggil publish_command." % [
			_used_cp + cost, MAX_CP, tool_name, cost, MAX_CP - _used_cp
		]
		return _tool_error(tool_name, args, "cp_budget", budget_err)

	match tool_name:
		"inspect_matchup":
			var matchup := _tool_inspect_matchup()
			_record_tool_call(tool_name, args, cost, "ok")
			return {"ok": true, "message": JSON.stringify(matchup)}

		"read_episodic_memory":
			var entries := _tool_read_episodic_memory()
			_record_tool_call(tool_name, args, cost, "ok (%d entri)" % entries.size())
			return {"ok": true, "message": JSON.stringify({"entries": entries})}

		"set_mdp_prior":
			var raw_val: Variant = args["belief_success"]
			var val := clampf(float(raw_val), MIN_PRIOR, MAX_PRIOR)
			_used_cp += cost
			_set_override("belief_success", val)
			_record_tool_call(tool_name, args, cost, "ok")
			return {"ok": true, "message": JSON.stringify({"status": "ok", "belief_success": val, "remaining_cp": MAX_CP - _used_cp})}

		"mutate_arena_buff":
			var raw_type := str(args["buff_type"])
			_used_cp += cost
			_set_override("buff_type", raw_type)
			_record_tool_call(tool_name, args, cost, "ok")
			return {"ok": true, "message": JSON.stringify({"status": "ok", "buff_type": raw_type, "remaining_cp": MAX_CP - _used_cp})}

		"publish_command":
			var taunt := str(args["taunt"]).strip_edges()
			if taunt.is_empty():
				return _tool_error(tool_name, args, "schema_validation", "taunt tidak boleh kosong.")
			if taunt.length() > 120:
				taunt = taunt.substr(0, 120)
			_record_tool_call(tool_name, args, cost, "published")
			return {"ok": true, "published": true, "taunt": taunt, "message": JSON.stringify({"status": "published"})}

	return {"ok": false, "message": "ERROR: Tool tidak ditangani."}


func _validate_tool_arguments(tool_name: String, raw_args: Variant) -> String:
	if not raw_args is Dictionary:
		return "arguments harus berupa objek JSON yang valid."
	var schema := _tool_parameters_for(tool_name)
	if schema.is_empty():
		return "Schema untuk tool '%s' tidak tersedia." % tool_name
	var args: Dictionary = raw_args
	var properties: Dictionary = schema.get("properties", {})
	for required_key in schema.get("required", []):
		if not args.has(required_key):
			return "Field wajib '%s' tidak ditemukan." % required_key
	for key in args:
		if not properties.has(key):
			return "Field '%s' tidak terdaftar dalam schema." % key
		var property: Dictionary = properties[key]
		match str(property.get("type", "")):
			"number":
				if not (args[key] is int or args[key] is float):
					return "Field '%s' harus bertipe number." % key
				if property.has("minimum") and float(args[key]) < float(property["minimum"]):
					return "Field '%s' lebih kecil dari minimum %.2f." % [key, float(property["minimum"])]
				if property.has("maximum") and float(args[key]) > float(property["maximum"]):
					return "Field '%s' lebih besar dari maksimum %.2f." % [key, float(property["maximum"])]
			"string":
				if not args[key] is String:
					return "Field '%s' harus bertipe string." % key
		if property.has("enum") and not property["enum"].has(args[key]):
			return "Field '%s' bernilai invalid; pilihan: %s." % [key, ", ".join(property["enum"])]
	if not args.has("thought") or not args["thought"] is String or str(args["thought"]).strip_edges().is_empty():
		return "Field wajib 'thought' harus berupa string non-kosong."
	return ""


func _tool_parameters_for(tool_name: String) -> Dictionary:
	for tool in _build_tool_schemas():
		var function_schema: Dictionary = tool.get("function", {})
		if str(function_schema.get("name", "")) == tool_name:
			return function_schema.get("parameters", {})
	return {}


func _tool_error(tool_name: String, args: Dictionary, category: String, reason: String) -> Dictionary:
	_log_guardrail("%s: %s" % [category.to_upper(), reason])
	_record_tool_call(tool_name, args, int(TOOL_COSTS.get(tool_name, 0)), "BLOCKED: " + category)
	return {
		"ok": false,
		"message": JSON.stringify({"ok": false, "error": reason, "guardrail": category, "remaining_cp": MAX_CP - _used_cp})
	}


func _record_tool_call(tool_name: String, args: Dictionary, cost: int, status: String) -> void:
	var clean_args := args.duplicate(true)
	# CoT sudah punya bagian tersendiri; mengecualikannya menjaga daftar tool tetap ringkas.
	clean_args.erase("thought")
	debug_logs["tools"].append("%s args=%s | biaya=%d CP | status=%s | CP tersisa=%d/%d" % [
		tool_name, JSON.stringify(clean_args), cost, status, MAX_CP - _used_cp, MAX_CP
	])


func _tool_inspect_matchup() -> Dictionary:
	var gs = _get_game_state()
	if gs == null:
		return {"error": "GameState tidak tersedia"}

	var mc_loadout: Dictionary = gs.mc_loadout if "mc_loadout" in gs else {}
	var npc_loadout: Dictionary = gs.npc_loadout if "npc_loadout" in gs else {}
	var mc_base: Dictionary = gs.mc_base_stats if "mc_base_stats" in gs else {"attack": 30, "defense": 0, "hp": 100}
	var npc_base: Dictionary = gs.npc_base_stats if "npc_base_stats" in gs else {"attack": 30, "defense": 0, "hp": 100}

	var mc_elem := str(mc_loadout.get("element", "Fire"))
	var npc_elem := str(npc_loadout.get("element", "Water"))
	var npc_mult := _element_multiplier(npc_elem, mc_elem)
	var relation := "equal"
	if npc_mult > 1.0:
		relation = "npc_advantage"
	elif npc_mult < 1.0:
		relation = "npc_disadvantage"

	return {
		"mc": {
			"element": mc_elem,
			"stats": _compute_total_stats(mc_loadout, mc_base),
			"equipment": _equipment_summary(mc_loadout)
		},
		"npc": {
			"element": npc_elem,
			"stats": _compute_total_stats(npc_loadout, npc_base),
			"equipment": _equipment_summary(npc_loadout)
		},
		"map": str(gs.get("selected_map")) if "selected_map" in gs else "",
		"element_relation": relation,
		"npc_element_multiplier": npc_mult,
		"remaining_cp": MAX_CP - _used_cp
	}


func _equipment_summary(loadout: Dictionary) -> Dictionary:
	var equipment := {}
	for category in ["weapon", "armor", "accessory"]:
		var item: Dictionary = loadout.get(category, {})
		equipment[category] = {
			"name": str(item.get("name", "None")),
			"attack": int(item.get("atk", item.get("power", 0))),
			"defense": int(item.get("def", item.get("defense", 0))),
			"hp": int(item.get("hp", 0))
		}
	return equipment


func _tool_read_episodic_memory() -> Array:
	if _memory_override != null and _memory_override.has_method("read_entries"):
		return _memory_override.read_entries()
	if ResourceLoader.exists(MEMORY_SCRIPT_PATH):
		var mem_script = load(MEMORY_SCRIPT_PATH)
		if mem_script != null and mem_script.has_method("read_entries"):
			return mem_script.read_entries()
	return []


func _set_override(key: String, value: Variant) -> void:
	var gs = _get_game_state()
	if gs == null or not ("commander_overrides" in gs):
		return
	var overrides: Dictionary = gs.commander_overrides
	overrides[key] = value
	gs.commander_overrides = overrides


func _finish_planning(taunt: String) -> void:
	_is_planning = false
	if _session_timer != null:
		_session_timer.stop()
	command_ready.emit(taunt)


func _try_failover_or_fallback(reason: String) -> void:
	_log_guardrail("Key/Provider #%d gagal: %s" % [_provider_index + 1, reason])
	_provider_index += 1
	if _provider_index < _active_providers.size():
		_turn_count = maxi(0, _turn_count - 1)
		var next_p: Dictionary = _active_providers[_provider_index]
		_log_guardrail("Failover ke API key #%d (%s - %s)" % [_provider_index + 1, str(next_p["name"]), str(next_p["model"])])
		_dispatch_next_plan_turn()
	else:
		_log_guardrail("FALLBACK: Semua API key/provider gagal (%s)." % reason)
		_fallback_to_default()


func _on_session_timeout() -> void:
	if not _is_planning:
		return
	if _http_plan != null:
		_http_plan.cancel_request()
	_log_guardrail("FALLBACK: Timeout > %.1f detik." % REQUEST_TIMEOUT)
	_fallback_to_default()


func _fallback_to_default() -> void:
	_is_planning = false
	if _session_timer != null:
		_session_timer.stop()
	var gs = _get_game_state()
	if gs != null and "commander_overrides" in gs:
		gs.commander_overrides = {}
	command_ready.emit(DEFAULT_TAUNT)


func _on_reflect_request_completed(result: int, response_code: int, _headers: PackedStringArray, body: PackedByteArray) -> void:
	if result != HTTPRequest.RESULT_SUCCESS or response_code < 200 or response_code >= 300:
		_reflect_provider_index += 1
		if _reflect_provider_index < _reflect_providers.size():
			_dispatch_reflection_request()
		return
	var parsed: Variant = null
	if body.size() > 0:
		parsed = JSON.parse_string(body.get_string_from_utf8())
	var body_dict: Dictionary = parsed if parsed is Dictionary else {}
	_handle_reflection_response(response_code, body_dict)


func _handle_reflection_response(response_code: int, body_dict: Dictionary) -> void:
	if response_code < 200 or response_code >= 300:
		return
	var choices: Array = body_dict.get("choices", [])
	if choices.is_empty() or not (choices[0] is Dictionary):
		return
	var msg: Dictionary = choices[0].get("message", {})
	var sentence := _single_reflection_sentence(str(msg.get("content", "")))
	if sentence.is_empty():
		return
	if _memory_override != null and _memory_override.has_method("append_entry"):
		_memory_override.append_entry(sentence)
	elif ResourceLoader.exists(MEMORY_SCRIPT_PATH):
		var mem_script = load(MEMORY_SCRIPT_PATH)
		if mem_script != null and mem_script.has_method("append_entry"):
			mem_script.append_entry(sentence)


func _single_reflection_sentence(text: String) -> String:
	var sentence := text.strip_edges().replace("\n", " ").replace("\r", " ")
	var sentence_end := -1
	for index in range(sentence.length()):
		if sentence[index] in [".", "!", "?"]:
			sentence_end = index
			break
	if sentence_end >= 0:
		sentence = sentence.substr(0, sentence_end + 1)
	var words := sentence.split(" ", false)
	if words.size() > 25:
		words = words.slice(0, 25)
		sentence = " ".join(words).strip_edges()
	if not sentence.is_empty() and not sentence.ends_with(".") and not sentence.ends_with("!") and not sentence.ends_with("?"):
		sentence += "."
	return sentence


func _build_provider_chain() -> Array:
	var cfg := _load_api_config()
	var chain: Array = []
	var seen_keys: Dictionary = {}

	for groq_key in _split_keys(str(cfg.get("groq_api_keys", "")), str(cfg.get("groq_api_key", ""))):
		if seen_keys.has(groq_key):
			continue
		seen_keys[groq_key] = true
		chain.append({
			"name": "groq",
			"endpoint": GROQ_ENDPOINT,
			"model": str(cfg.get("groq_model", GROQ_DEFAULT_MODEL)),
			"api_key": groq_key
		})

	for gemini_key in _split_keys(str(cfg.get("gemini_api_keys", "")), str(cfg.get("gemini_api_key", ""))):
		if seen_keys.has(gemini_key):
			continue
		seen_keys[gemini_key] = true
		chain.append({
			"name": "gemini",
			"endpoint": GEMINI_ENDPOINT,
			"model": str(cfg.get("gemini_model", GEMINI_DEFAULT_MODEL)),
			"api_key": gemini_key
		})

	for generic_key in _split_keys(str(cfg.get("llm_api_keys", "")), str(cfg.get("llm_api_key", ""))):
		if seen_keys.has(generic_key):
			continue
		seen_keys[generic_key] = true
		if generic_key.begins_with("AIza"):
			chain.append({
				"name": "gemini",
				"endpoint": GEMINI_ENDPOINT,
				"model": str(cfg.get("gemini_model", GEMINI_DEFAULT_MODEL)),
				"api_key": generic_key
			})
		else:
			chain.append({
				"name": "groq",
				"endpoint": GROQ_ENDPOINT,
				"model": str(cfg.get("groq_model", GROQ_DEFAULT_MODEL)),
				"api_key": generic_key
			})

	return chain


func _split_keys(multi_str: String, single_str: String) -> Array[String]:
	var result: Array[String] = []
	for raw_block in [multi_str, single_str]:
		if raw_block.strip_edges().is_empty():
			continue
		for part in raw_block.split(",", false):
			var k: String = str(part).strip_edges()
			if not k.is_empty() and not result.has(k):
				result.append(k)
	return result


func _load_api_config() -> Dictionary:
	var cfg := {
		"llm_api_key": OS.get_environment("LLM_API_KEY").strip_edges(),
		"llm_api_keys": OS.get_environment("LLM_API_KEYS").strip_edges(),
		"groq_api_key": OS.get_environment("GROQ_API_KEY").strip_edges(),
		"groq_api_keys": OS.get_environment("GROQ_API_KEYS").strip_edges(),
		"gemini_api_key": OS.get_environment("GEMINI_API_KEY").strip_edges(),
		"gemini_api_keys": OS.get_environment("GEMINI_API_KEYS").strip_edges(),
		"groq_model": GROQ_DEFAULT_MODEL,
		"gemini_model": GEMINI_DEFAULT_MODEL
	}

	if FileAccess.file_exists(CONFIG_PATH):
		var file_cfg := ConfigFile.new()
		if file_cfg.load(CONFIG_PATH) == OK:
			for k in ["llm_api_key", "llm_api_keys", "groq_api_key", "groq_api_keys", "gemini_api_key", "gemini_api_keys", "groq_model", "gemini_model"]:
				var val := str(file_cfg.get_value("llm", k, "")).strip_edges()
				if not val.is_empty():
					cfg[k] = val

	if FileAccess.file_exists(ENV_PATH):
		var f := FileAccess.open(ENV_PATH, FileAccess.READ)
		if f != null:
			while not f.eof_reached():
				var line := f.get_line().strip_edges()
				if line.is_empty() or line.begins_with("#") or not line.contains("="):
					continue
				var parts := line.split("=", true, 1)
				if parts.size() < 2:
					continue
				var env_key := parts[0].strip_edges()
				var env_val := parts[1].strip_edges().trim_prefix("\"").trim_suffix("\"").trim_prefix("'").trim_suffix("'")
				match env_key:
					"LLM_API_KEY":
						if cfg["llm_api_key"].is_empty():
							cfg["llm_api_key"] = env_val
					"LLM_API_KEYS":
						if cfg["llm_api_keys"].is_empty():
							cfg["llm_api_keys"] = env_val
					"GROQ_API_KEY":
						if cfg["groq_api_key"].is_empty():
							cfg["groq_api_key"] = env_val
					"GROQ_API_KEYS":
						if cfg["groq_api_keys"].is_empty():
							cfg["groq_api_keys"] = env_val
					"GEMINI_API_KEY":
						if cfg["gemini_api_key"].is_empty():
							cfg["gemini_api_key"] = env_val
					"GEMINI_API_KEYS":
						if cfg["gemini_api_keys"].is_empty():
							cfg["gemini_api_keys"] = env_val
					"GROQ_MODEL":
						if not env_val.is_empty():
							cfg["groq_model"] = env_val
					"GEMINI_MODEL":
						if not env_val.is_empty():
							cfg["gemini_model"] = env_val

	return cfg


func _build_headers(api_key: String) -> PackedStringArray:
	return PackedStringArray([
		"Content-Type: application/json",
		"Authorization: Bearer %s" % api_key
	])


func _build_system_prompt() -> String:
	return (
		"Kamu adalah Komandan Strategis NPC di game Turn-Based RPG. "
		+ "Aturan elemen: Fire > Nature > Water > Fire (unggul 1.25x, lemah 0.85x). "
		+ "Modal anggaranmu TEPAT 2 CP (Commander Point). "
		+ "Langkah wajib: 1) Panggil inspect_matchup dan read_episodic_memory (0 CP). "
		+ "2) Sertakan field thought non-kosong pada SETIAP tool call sebagai ringkasan alasan singkat yang dapat ditampilkan; jangan menaruhnya di field content. Lalu pilih strategi: "
		+ "set_mdp_prior(belief_success) [1 CP, rentang 0.1-0.95] dan/atau mutate_arena_buff(buff_type) [2 CP, ATTACK/DEFEND/HEAL]. "
		+ "Jangan melebihi total 2 CP. "
		+ "3) Wajib akhiri sesi dengan memanggil publish_command(taunt) [0 CP, maks 120 karakter]."
	)


func _build_tool_schemas() -> Array:
	# Minta rationale singkat yang layak tampil di UI, bukan uraian penalaran privat langkah demi langkah.
	var thought_property := {
		"type": "string",
		"description": "Ringkasan alasan singkat yang dapat ditampilkan: mengapa tool ini dipanggil berdasarkan matchup, memori, dan sisa CP."
	}
	return [
		{
			"type": "function",
			"function": {
				"name": "inspect_matchup",
				"description": "Membaca elemen dan total stat (attack, defense, hp) MC vs NPC serta keunggulan elemen.",
				"parameters": {"type": "object", "properties": {"thought": thought_property.duplicate(true)}, "required": ["thought"]}
			}
		},
		{
			"type": "function",
			"function": {
				"name": "read_episodic_memory",
				"description": "Membaca maksimal 5 catatan pelajaran dari pertarungan sebelumnya.",
				"parameters": {"type": "object", "properties": {"thought": thought_property.duplicate(true)}, "required": ["thought"]}
			}
		},
		{
			"type": "function",
			"function": {
				"name": "set_mdp_prior",
				"description": "Mengatur belief_success awal DecisionEngine (biaya 1 CP). Default Tahap 4 adalah 0.65.",
				"parameters": {
					"type": "object",
					"properties": {
						"belief_success": {"type": "number", "description": "Nilai prior yang di-clamp pada rentang 0.1 sampai 0.95"},
						"thought": thought_property.duplicate(true)
					},
					"required": ["belief_success", "thought"]
				}
			}
		},
		{
			"type": "function",
			"function": {
				"name": "mutate_arena_buff",
				"description": "Mengubah jenis ramuan buff di arena (biaya 2 CP).",
				"parameters": {
					"type": "object",
					"properties": {
						"buff_type": {"type": "string", "enum": ["ATTACK", "DEFEND", "HEAL"]},
						"thought": thought_property.duplicate(true)
					},
					"required": ["buff_type", "thought"]
				}
			}
		},
		{
			"type": "function",
			"function": {
				"name": "publish_command",
				"description": "Mengakhiri perencanaan dan mengirim dialog gertakan ke layar Versus Preview (0 CP).",
				"parameters": {
					"type": "object",
					"properties": {
						"taunt": {"type": "string", "description": "Pesan gertakan singkat maks 120 karakter"},
						"thought": thought_property.duplicate(true)
					},
					"required": ["taunt", "thought"]
				}
			}
		}
	]


func _parse_tool_args(raw_args: Variant) -> Variant:
	if raw_args is Dictionary:
		return raw_args
	if raw_args is String:
		var parsed: Variant = JSON.parse_string(raw_args)
		return parsed
	return null


func _compute_total_stats(loadout: Dictionary, base_stats: Dictionary) -> Dictionary:
	var totals := {
		"attack": int(base_stats.get("attack", 30)),
		"defense": int(base_stats.get("defense", 0)),
		"hp": int(base_stats.get("hp", 100))
	}
	for category in ["weapon", "armor", "accessory"]:
		var item: Dictionary = loadout.get(category, {})
		totals["attack"] += int(item.get("atk", item.get("power", 0)))
		totals["defense"] += int(item.get("def", item.get("defense", 0)))
		totals["hp"] += int(item.get("hp", 0))
	return totals


func _element_multiplier(attacker: String, defender: String) -> float:
	if (attacker == "Fire" and defender == "Nature") or (attacker == "Nature" and defender == "Water") or (attacker == "Water" and defender == "Fire"):
		return 1.25
	if (attacker == "Nature" and defender == "Fire") or (attacker == "Water" and defender == "Nature") or (attacker == "Fire" and defender == "Water"):
		return 0.85
	return 1.0


func _get_game_state():
	if _game_state_override != null:
		return _game_state_override
	return get_node_or_null("/root/GameState")


func _log_guardrail(entry: String) -> void:
	debug_logs["guardrail"].append(entry)

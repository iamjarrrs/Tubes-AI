extends SceneTree

const COMMANDER_SCRIPT := preload("res://scripts/ai/commander_agent.gd")

var passed := 0
var failed := 0


class MockGameState extends Node:
	var mc_base_stats: Dictionary = {"attack": 30, "defense": 0, "hp": 100}
	var npc_base_stats: Dictionary = {"attack": 30, "defense": 0, "hp": 100}
	var mc_loadout: Dictionary = {
		"element": "Fire",
		"weapon": {"name": "Flame Sword", "atk": 15, "def": 0, "hp": 0},
		"armor": {"name": "Leather Vest", "atk": 0, "def": 5, "hp": 0},
		"accessory": {}
	}
	var npc_loadout: Dictionary = {
		"element": "Nature",
		"weapon": {"name": "Leaf Blade", "atk": 14, "def": 0, "hp": 0},
		"armor": {"name": "Forest Cloak", "atk": 0, "def": 8, "hp": 0},
		"accessory": {}
	}
	var commander_overrides: Dictionary = {}


class MockMemory:
	static func read_entries() -> Array:
		return ["MC Fire agresif mengincar buff lebih dulu."]


func _init() -> void:
	call_deferred("_run_tests")


func _run_tests() -> void:
	_test_valid_planning_and_memory()
	_test_cp_guardrail_and_self_correction()
	_test_invalid_parameter_guardrail()
	_test_multi_key_rate_limit_failover()
	_test_http_failure_fallback()
	_test_max_turns_fallback()

	print("Commander Guardrail tests: %d passed, %d failed" % [passed, failed])
	quit(1 if failed > 0 else 0)


func _test_valid_planning_and_memory() -> void:
	var agent = COMMANDER_SCRIPT.new()
	var gs := MockGameState.new()
	agent._game_state_override = gs
	agent._memory_override = MockMemory

	var emitted := []
	agent.command_ready.connect(func(taunt: String): emitted.append(taunt))

	var step := [0]
	agent._mock_transport = func(_mode: String, _payload: Dictionary) -> Dictionary:
		step[0] += 1
		match step[0]:
			1:
				return _mock_tool_response("Cek matchup dan memori dulu.", [
					{"id": "c1", "function": {"name": "inspect_matchup", "arguments": "{}"}},
					{"id": "c2", "function": {"name": "read_episodic_memory", "arguments": "{}"}}
				])
			2:
				return _mock_tool_response("Kalah elemen Fire, turunkan prior ke 0.25.", [
					{"id": "c3", "function": {"name": "set_mdp_prior", "arguments": "{\"prior_value\": 0.25}"}}
				])
			_:
				return _mock_tool_response("Publikasikan perintah.", [
					{"id": "c4", "function": {"name": "publish_command", "arguments": "{\"taunt\": \"Jangan harap bisa merebut peti!\"}"}}
				])

	agent.plan_pre_arena()

	_check(emitted.size() == 1, "Sinyal command_ready dipancarkan sekali")
	_check(is_equal_approx(float(gs.commander_overrides.get("belief_success", -1.0)), 0.25), "set_mdp_prior menulis belief_success ke commander_overrides")
	_check(not gs.commander_overrides.has("buff_type"), "buff_type tidak ditulis jika tidak dipanggil")
	_check(agent.debug_logs["cot"].size() == 3, "CoT tercatat untuk setiap turn")
	_check(agent.debug_logs["tools"].size() == 4, "Log tool mencatat ke-4 pemanggilan tool")


func _test_cp_guardrail_and_self_correction() -> void:
	var agent = COMMANDER_SCRIPT.new()
	var gs := MockGameState.new()
	agent._game_state_override = gs
	agent._memory_override = MockMemory

	var emitted := []
	agent.command_ready.connect(func(taunt: String): emitted.append(taunt))

	var step := [0]
	var saw_tool_error := [false]
	agent._mock_transport = func(_mode: String, payload: Dictionary) -> Dictionary:
		step[0] += 1
		match step[0]:
			1:
				# Pakai 1 CP dulu
				return _mock_tool_response("Gunakan 1 CP untuk set_mdp_prior.", [
					{"id": "c1", "function": {"name": "set_mdp_prior", "arguments": "{\"prior_value\": 0.3}"}}
				])
			2:
				# Pelanggaran: coba tambah mutate_arena_buff (2 CP) -> total 3 CP > 2 CP!
				return _mock_tool_response("Coba ganti buff jadi DEFENSE.", [
					{"id": "c2", "function": {"name": "mutate_arena_buff", "arguments": "{\"buff_type\": \"DEFENSE\"}"}}
				])
			_:
				# Verifikasi error dari Guardrail masuk ke context sebagai role: "tool"
				var msgs: Array = payload.get("messages", [])
				for m in msgs:
					if m is Dictionary and m.get("role") == "tool" and str(m.get("content", "")).contains("CP budget exceeded"):
						saw_tool_error[0] = true
				# LLM mengoreksi diri dengan publish_command
				return _mock_tool_response("Budget tidak cukup, akhiri dengan prior 0.3.", [
					{"id": "c3", "function": {"name": "publish_command", "arguments": "{\"taunt\": \"Formasi siap tempur!\"}"}}
				])

	agent.plan_pre_arena()

	_check(saw_tool_error[0], "Pelanggaran 3 CP mengembalikan error sebagai role: tool")
	_check(not gs.commander_overrides.has("buff_type"), "Guardrail memblokir mutate_arena_buff saat CP melebihi 2")
	_check(is_equal_approx(float(gs.commander_overrides.get("belief_success", -1.0)), 0.3), "Override sah sebelumnya tetap dipertahankan setelah self-correction")
	_check(emitted.size() == 1 and emitted[0] == "Formasi siap tempur!", "Self-correction berhasil menyelesaikan sesi dengan publish_command")
	_check(agent.debug_logs["guardrail"].size() >= 1, "Pelanggaran CP tercatat di debug_logs.guardrail")


func _test_invalid_parameter_guardrail() -> void:
	var agent = COMMANDER_SCRIPT.new()
	var gs := MockGameState.new()
	agent._game_state_override = gs

	var emitted := []
	agent.command_ready.connect(func(taunt: String): emitted.append(taunt))

	var step := [0]
	agent._mock_transport = func(_mode: String, _payload: Dictionary) -> Dictionary:
		step[0] += 1
		if step[0] == 1:
			return _mock_tool_response("Uji argumen invalid.", [
				{"id": "c1", "function": {"name": "set_mdp_prior", "arguments": "{\"prior_value\": 1.8}"}},
				{"id": "c2", "function": {"name": "mutate_arena_buff", "arguments": "{\"buff_type\": \"SPEED\"}"}}
			])
		return _mock_tool_response("Akhiri sesi.", [
			{"id": "c3", "function": {"name": "publish_command", "arguments": "{\"taunt\": \"Siap bertarung!\"}"}}
		])

	agent.plan_pre_arena()

	_check(gs.commander_overrides.is_empty(), "Argumen di luar rentang/enum ditolak oleh Guardrail")
	_check(agent.debug_logs["guardrail"].size() == 2, "Kedua pelanggaran parameter tercatat di guardrail log")


func _test_multi_key_rate_limit_failover() -> void:
	var agent = COMMANDER_SCRIPT.new()
	var gs := MockGameState.new()
	agent._game_state_override = gs

	var emitted := []
	agent.command_ready.connect(func(taunt: String): emitted.append(taunt))

	var attempt := [0]
	agent._mock_transport = func(_mode: String, _payload: Dictionary) -> Dictionary:
		attempt[0] += 1
		if attempt[0] == 1:
			# Simulasi API key #1 kena limit (HTTP 429)
			return {"result": HTTPRequest.RESULT_SUCCESS, "code": 429, "body": {}}
		return _mock_tool_response("Key #2 berhasil, pasang buff DEFENSE.", [
			{"id": "c1", "function": {"name": "mutate_arena_buff", "arguments": "{\"buff_type\": \"DEFENSE\"}"}},
			{"id": "c2", "function": {"name": "publish_command", "arguments": "{\"taunt\": \"Cadangan siap bertempur!\"}"}}
		])

	agent.plan_pre_arena()
	# Simulasikan bahwa ada 2 key di chain sebelum _try_failover_or_fallback dipanggil:
	# (Di _mock_transport tanpa key env, _active_providers kosong sehingga attempt 1 memicu fallback;
	# kita uji langsung _active_providers 2 key dengan _handle_plan_http_result)
	var agent2 = COMMANDER_SCRIPT.new()
	var gs2 := MockGameState.new()
	agent2._game_state_override = gs2
	var emitted2 := []
	agent2.command_ready.connect(func(taunt: String): emitted2.append(taunt))
	agent2._reset_session_state()
	agent2._is_planning = true
	agent2._active_providers = [
		{"name": "gemini", "endpoint": "https://example.com", "model": "gemini-3.5-flash-lite", "api_key": "AIzaKey1"},
		{"name": "gemini", "endpoint": "https://example.com", "model": "gemini-3.5-flash-lite", "api_key": "AIzaKey2"}
	]
	var attempt2 := [0]
	agent2._mock_transport = func(_mode: String, _payload: Dictionary) -> Dictionary:
		attempt2[0] += 1
		if attempt2[0] == 1:
			return {"result": HTTPRequest.RESULT_SUCCESS, "code": 429, "body": {}}
		return _mock_tool_response("Key #2 sukses.", [
			{"id": "c1", "function": {"name": "mutate_arena_buff", "arguments": "{\"buff_type\": \"DEFENSE\"}"}},
			{"id": "c2", "function": {"name": "publish_command", "arguments": "{\"taunt\": \"Cadangan siap bertempur!\"}"}}
		])
	agent2._dispatch_next_plan_turn()

	_check(agent2._provider_index == 1, "HTTP 429 pada key #1 otomatis berpindah ke key #2")
	_check(gs2.commander_overrides.get("buff_type", "") == "DEFENSE", "Key #2 berhasil mengeksekusi tool tanpa jatuh ke fallback")
	_check(emitted2.size() == 1 and emitted2[0] == "Cadangan siap bertempur!", "Key #2 memancarkan command_ready dengan benar")


func _test_http_failure_fallback() -> void:
	var agent = COMMANDER_SCRIPT.new()
	var gs := MockGameState.new()
	gs.commander_overrides = {"belief_success": 0.2}
	agent._game_state_override = gs

	var emitted := []
	agent.command_ready.connect(func(taunt: String): emitted.append(taunt))

	agent._mock_transport = func(_mode: String, _payload: Dictionary) -> Dictionary:
		return {"result": HTTPRequest.RESULT_TIMEOUT, "code": 0, "body": {}}

	agent.plan_pre_arena()

	_check(gs.commander_overrides.is_empty(), "Fallback mereset commander_overrides menjadi kosong")
	_check(emitted.size() == 1 and emitted[0] == COMMANDER_SCRIPT.DEFAULT_TAUNT, "Fallback memancarkan command_ready dengan dialog default")
	var has_fallback_log := false
	for entry in agent.debug_logs["guardrail"]:
		if str(entry).contains("FALLBACK"):
			has_fallback_log = true
	_check(has_fallback_log, "Status FALLBACK tercatat di debug_logs.guardrail")


func _test_max_turns_fallback() -> void:
	var agent = COMMANDER_SCRIPT.new()
	var gs := MockGameState.new()
	agent._game_state_override = gs

	var emitted := []
	agent.command_ready.connect(func(taunt: String): emitted.append(taunt))

	agent._mock_transport = func(_mode: String, _payload: Dictionary) -> Dictionary:
		# Selalu memanggil inspect_matchup tanpa pernah publish_command
		return _mock_tool_response("Masih berpikir...", [
			{"id": "c1", "function": {"name": "inspect_matchup", "arguments": "{}"}}
		])

	agent.plan_pre_arena()

	_check(gs.commander_overrides.is_empty(), "Melebihi MAX_TURNS memicu fallback dan reset overrides")
	_check(emitted.size() == 1 and emitted[0] == COMMANDER_SCRIPT.DEFAULT_TAUNT, "Melebihi MAX_TURNS memancarkan taunt default")


func _mock_tool_response(thought: String, tool_calls: Array) -> Dictionary:
	return {
		"result": HTTPRequest.RESULT_SUCCESS,
		"code": 200,
		"body": {
			"choices": [
				{
					"message": {
						"role": "assistant",
						"content": thought,
						"tool_calls": tool_calls
					}
				}
			]
		}
	}


func _check(condition: bool, label: String) -> void:
	if condition:
		passed += 1
		print("PASS: " + label)
	else:
		failed += 1
		push_error("FAIL: " + label)

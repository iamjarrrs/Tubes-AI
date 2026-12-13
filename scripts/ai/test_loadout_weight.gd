extends SceneTree

const GAME_STATE_SCRIPT := preload("res://scripts/game_state.gd")
const LOADOUT_MANAGER_SCRIPT := preload("res://scripts/ai/ai_loadout_manager.gd")

var passed := 0
var failed := 0

func _init() -> void:
	call_deferred("_run_tests")

func _run_tests() -> void:
	_test_game_state_loadout_weight()
	_test_csp_and_annealing_weight()
	print("Loadout Weight tests: %d passed, %d failed" % [passed, failed])
	quit(1 if failed > 0 else 0)

func _test_game_state_loadout_weight() -> void:
	var game_state = GAME_STATE_SCRIPT.new()
	for map_name in ["Aqua", "Forest", "Volcano"]:
		game_state.selected_map = map_name
		for element in ["Fire", "Water", "Nature"]:
			for _attempt in range(20):
				game_state.npc_loadout["element"] = element
				game_state.choose_npc_loadout()
				var weight := _loadout_weight(game_state.npc_loadout)
				_check(weight <= game_state.MAX_LOADOUT_WEIGHT, "%s/%s NPC loadout %d <= %d" % [map_name, element, weight, game_state.MAX_LOADOUT_WEIGHT])

			var fallback: Dictionary = game_state._fallback_npc_loadout(element)
			_check(_loadout_weight(fallback) <= game_state.MAX_LOADOUT_WEIGHT, "%s/%s fallback mematuhi batas berat" % [map_name, element])
	game_state.free()

func _test_csp_and_annealing_weight() -> void:
	var manager = LOADOUT_MANAGER_SCRIPT.new()
	for element in ["Fire", "Water", "Nature"]:
		var valid_combinations: Array = manager.get_valid_combinations(element)
		_check(not valid_combinations.is_empty(), "%s memiliki kombinasi CSP" % element)
		for combination in valid_combinations:
			_check(_loadout_weight(combination) <= manager.MAX_WEIGHT, "%s kombinasi CSP tidak overweight" % element)

		var annealed: Dictionary = manager.run_simulated_annealing(50.0, "Fire", element)
		_check(not annealed.is_empty(), "%s Simulated Annealing mengembalikan loadout" % element)
		_check(_loadout_weight(annealed) <= manager.MAX_WEIGHT, "%s hasil Simulated Annealing mematuhi batas" % element)

	var overweight := {
		"weapon": {"weight": 30, "atk": 15, "power": 15, "element": "Fire"},
		"armor": {"weight": 35, "def": 12, "element": "Fire"},
		"accessory": {"weight": 20, "atk": 5, "def": 5, "element": "Neutral"}
	}
	_check(_loadout_weight(overweight) == 85, "Kasus regresi Flame Sword + Flame Mail + Gem berjumlah 85")
	_check(manager.evaluate_fitness(overweight, "Fire", 50.0, "Nature") <= -200000.0, "Fitness menolak keras kombinasi yang kelebihan 20 berat")
	_check(_loadout_weight(manager._fallback_combination("Fire")) <= manager.MAX_WEIGHT, "Fallback solver valid walau domain CSP kosong")
	manager.free()

func _loadout_weight(loadout: Dictionary) -> int:
	var total_weight := 0
	for category in ["weapon", "armor", "accessory"]:
		var item: Dictionary = loadout.get(category, {})
		total_weight += int(item.get("weight", 0))
	return total_weight

func _check(condition: bool, label: String) -> void:
	if condition:
		passed += 1
	else:
		failed += 1
		push_error("FAIL: " + label)
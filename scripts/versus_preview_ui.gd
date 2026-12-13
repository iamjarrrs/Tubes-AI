extends CanvasLayer

@onready var mc_cards: HBoxContainer = $CenterContainer/PanelContainer/Content/MCCards
@onready var npc_cards: HBoxContainer = $CenterContainer/PanelContainer/Content/NPCCards
@onready var game_state: Node = get_node("/root/GameState")

const CLOUD_BUBBLE_TEX_PATH := "res://assets/ui/commander_cloud_bubble.png"

var start_button: TextureButton
var commander_bubble: Control
var commander_cloud_panel: Control
var commander_status_label: Label
var commander_taunt_label: Label
var commander_ready_received := false
var _commander_used_fallback := false
var commander_fallback_timer: Timer
var _float_time := 0.0
var _bubble_base_y := 112.0

func _ready() -> void:
	_set_map_background()
	_setup_commander_ui()

	# 1. Ambil loadout MC
	var mc_loadout_variant = game_state.mc_loadout if "mc_loadout" in game_state else {}
	var mc_loadout: Dictionary = mc_loadout_variant if mc_loadout_variant is Dictionary else {}

	var mc_elem := str(mc_loadout.get("element", "Fire"))
	if mc_elem.is_empty():
		mc_elem = "Fire"

	var npc_source_variant = game_state.npc_loadout if "npc_loadout" in game_state else {}
	var npc_loadout: Dictionary = npc_source_variant if npc_source_variant is Dictionary else {}
	var npc_elem := str(npc_loadout.get("element", "Water"))
	if npc_elem.is_empty():
		npc_elem = "Water"


	# 5. Tampilkan ke UI
	$CenterContainer/PanelContainer/Content/MCName.text = "MC  |  ELEMENT: " + mc_elem.to_upper()
	$CenterContainer/PanelContainer/Content/NPCName.text = "NPC  |  ELEMENT: " + npc_elem.to_upper()
	_add_loadout_cards(mc_cards, mc_loadout)
	_add_loadout_cards(npc_cards, npc_loadout)
	$CenterContainer/PanelContainer/Content/StatsLabel.text = _make_stats_text(mc_loadout, npc_loadout)
	start_button = TextureButton.new()
	start_button.custom_minimum_size = Vector2(300.0, 53.0)
	start_button.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	start_button.focus_mode = Control.FOCUS_NONE
	start_button.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
	start_button.ignore_texture_size = true
	start_button.stretch_mode = TextureButton.STRETCH_SCALE
	start_button.texture_normal = load("res://assets/maps/btn_lanjut_ke_arena_normal.png") as Texture2D
	start_button.texture_hover = load("res://assets/maps/btn_lanjut_ke_arena_hover.png") as Texture2D
	start_button.texture_pressed = load("res://assets/maps/btn_lanjut_ke_arena_pressed.png") as Texture2D
	start_button.texture_disabled = start_button.texture_normal
	start_button.disabled = not commander_ready_received
	start_button.pressed.connect(_on_start_battle_pressed)
	$CenterContainer/PanelContainer/Content.add_child(start_button)

func _set_map_background() -> void:
	var selected_map: String = str(game_state.get("selected_map")).to_lower()
	var background_path := "res://assets/maps/map_aqua.jpg"
	if selected_map.contains("forest"):
		background_path = "res://assets/maps/map_forest.jpg"
	elif selected_map.contains("volcano"):
		background_path = "res://assets/maps/map_volcano.jpg"
	$MapBackground.texture = load(background_path)

func _add_loadout_cards(container: HBoxContainer, loadout: Dictionary) -> void:
	for category in ["weapon", "armor", "accessory"]:
		var item: Dictionary = loadout.get(category, {})
		_add_card(container, category.capitalize(), item)

func _make_stats_text(mc_loadout: Dictionary, npc_loadout: Dictionary) -> String:
	var mc_stats := _total_stats(mc_loadout, game_state.mc_base_stats)
	var npc_stats := _total_stats(npc_loadout, game_state.npc_base_stats)
	return "MC [%s]  ATK %d  |  DEF %d  |  HP %d  |  WT %d/%d\nNPC [%s]  ATK %d  |  DEF %d  |  HP %d  |  WT %d/%d" % [
		str(mc_loadout.get("element", "None")).to_upper(), mc_stats["attack"], mc_stats["defense"], mc_stats["hp"],
		_loadout_weight(mc_loadout), game_state.MAX_LOADOUT_WEIGHT,
		str(npc_loadout.get("element", "None")).to_upper(), npc_stats["attack"], npc_stats["defense"],
		npc_stats["hp"], _loadout_weight(npc_loadout), game_state.MAX_LOADOUT_WEIGHT
	]

func _loadout_weight(loadout: Dictionary) -> int:
	var weight := 0
	for category in ["weapon", "armor", "accessory"]:
		var item: Dictionary = loadout.get(category, {})
		weight += int(item.get("weight", 0))
	return weight

func _total_stats(loadout: Dictionary, base_stats: Dictionary) -> Dictionary:
	var totals := {
		"attack": int(base_stats.get("attack", 0)),
		"defense": int(base_stats.get("defense", 0)),
		"hp": int(base_stats.get("hp", 100))
	}
	var equipment_stats := _equipment_stats(loadout)
	totals["attack"] += equipment_stats["attack"]
	totals["defense"] += equipment_stats["defense"]
	for category in ["weapon", "armor", "accessory"]:
		var item: Dictionary = loadout.get(category, {})
		totals["hp"] += int(item.get("hp", 0))
	return totals

func _equipment_stats(loadout: Dictionary) -> Dictionary:
	var totals := {"attack": 0, "defense": 0}
	for category in ["weapon", "armor", "accessory"]:
		var item: Dictionary = loadout.get(category, {})
		totals["attack"] += _item_stat(item, "atk", "power")
		totals["defense"] += _item_stat(item, "def", "defense")
	return totals

func _item_stat(item: Dictionary, primary_key: String, fallback_key: String) -> int:
	return int(item.get(primary_key, item.get(fallback_key, 0)))

func _add_card(container: HBoxContainer, category: String, item: Dictionary) -> void:
	var item_name := str(item.get("name", "Not selected"))
	var item_slot := VBoxContainer.new()
	item_slot.alignment = BoxContainer.ALIGNMENT_CENTER
	item_slot.add_theme_constant_override("separation", 4)
	var card := PanelContainer.new()
	card.custom_minimum_size = Vector2(145, 190)
	var style := StyleBoxFlat.new()
	style.bg_color = Color("11191b", 1.0)
	style.border_color = Color("62b4a9")
	style.set_border_width_all(2)
	style.set_corner_radius_all(8)
	style.content_margin_left = 3.0
	style.content_margin_right = 3.0
	style.content_margin_top = 3.0
	style.content_margin_bottom = 3.0
	card.add_theme_stylebox_override("panel", style)
	var artwork := TextureRect.new()
	artwork.custom_minimum_size = Vector2(139, 184)
	artwork.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	artwork.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	artwork.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var artwork_path := _get_artwork_path(category.to_lower(), item_name)
	if not artwork_path.is_empty():
		artwork.texture = load(artwork_path)
	card.add_child(artwork)
	item_slot.add_child(card)
	var item_details := Label.new()
	item_details.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	item_details.add_theme_font_size_override("font_size", 14)
	item_details.add_theme_color_override("font_color", Color("e6ad62"))
	item_details.text = "Berat: %d" % int(item.get("weight", 0))
	item_slot.add_child(item_details)
	container.add_child(item_slot)

func _get_artwork_path(category: String, item_name: String) -> String:
	var file_name := item_name
	if item_name == "Berserker Amulet":
		file_name = "Berseker Amulet"
	var category_directory := ""
	match category:
		"weapon":
			category_directory = "equipment/weapons"
		"armor":
			category_directory = "equipment/armor"
		"accessory":
			category_directory = "equipment/accessories"
		_:
			return ""
	var path := "res://assets/%s/%s.jpg" % [category_directory, file_name]
	return path if ResourceLoader.exists(path) else ""

func _setup_commander_ui() -> void:
	_build_commander_floating_cloud()
	get_viewport().size_changed.connect(_position_commander_bubble)
	call_deferred("_position_commander_bubble")

	commander_fallback_timer = Timer.new()
	commander_fallback_timer.one_shot = true
	commander_fallback_timer.wait_time = 5.0
	commander_fallback_timer.timeout.connect(_on_commander_fallback)
	add_child(commander_fallback_timer)
	commander_fallback_timer.start()

	var commander_agent := get_node_or_null("/root/CommanderAgent")
	if commander_agent != null:
		if commander_agent.has_signal("command_ready"):
			commander_agent.connect("command_ready", _on_commander_command_ready)
		if commander_agent.has_method("plan_pre_arena"):
			commander_agent.call("plan_pre_arena")
		else:
			_on_commander_fallback()
	else:
		commander_status_label.text = "MOCK"
		var mock_timer := Timer.new()
		mock_timer.one_shot = true
		mock_timer.wait_time = 0.8
		mock_timer.timeout.connect(_run_mock_commander)
		add_child(mock_timer)
		mock_timer.start()

func _process(delta: float) -> void:
	if not is_instance_valid(commander_bubble):
		return
	_float_time += delta
	commander_bubble.position.y = _bubble_base_y + sin(_float_time * 2.4) * 5.0

func _build_commander_floating_cloud() -> void:
	var cloud_tex := load(CLOUD_BUBBLE_TEX_PATH) as Texture2D
	commander_bubble = Control.new()
	commander_bubble.mouse_filter = Control.MOUSE_FILTER_IGNORE

	if cloud_tex != null:
		var bubble_size := Vector2(380.0, 230.0)
		commander_bubble.custom_minimum_size = bubble_size
		commander_bubble.size = bubble_size
		add_child(commander_bubble)

		var cloud_bg := TextureRect.new()
		cloud_bg.mouse_filter = Control.MOUSE_FILTER_IGNORE
		cloud_bg.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
		cloud_bg.stretch_mode = TextureRect.STRETCH_SCALE
		cloud_bg.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
		cloud_bg.texture = cloud_tex
		# Mirror horizontal (sumbu vertikal) agar ekor awan mengarah ke kartu NPC di sebelah kanan
		cloud_bg.flip_h = true
		commander_bubble.add_child(cloud_bg)
		cloud_bg.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
		cloud_bg.custom_minimum_size = bubble_size

		var text_margin := MarginContainer.new()
		text_margin.mouse_filter = Control.MOUSE_FILTER_IGNORE
		text_margin.add_theme_constant_override("margin_left", 74)
		text_margin.add_theme_constant_override("margin_right", 78)
		text_margin.add_theme_constant_override("margin_top", 50)
		text_margin.add_theme_constant_override("margin_bottom", 62)
		commander_bubble.add_child(text_margin)
		text_margin.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
		commander_cloud_panel = text_margin

		var bubble_content := VBoxContainer.new()
		bubble_content.mouse_filter = Control.MOUSE_FILTER_IGNORE
		bubble_content.alignment = BoxContainer.ALIGNMENT_CENTER
		bubble_content.add_theme_constant_override("separation", 4)
		text_margin.add_child(bubble_content)

		var header_row := HBoxContainer.new()
		header_row.mouse_filter = Control.MOUSE_FILTER_IGNORE
		header_row.alignment = BoxContainer.ALIGNMENT_CENTER
		header_row.add_theme_constant_override("separation", 6)
		bubble_content.add_child(header_row)

		var speaker_label := Label.new()
		speaker_label.text = "COMMANDER"
		speaker_label.add_theme_font_size_override("font_size", 11)
		speaker_label.add_theme_color_override("font_color", Color("e6ad62"))
		header_row.add_child(speaker_label)

		commander_status_label = Label.new()
		commander_status_label.text = "Menganalisis..."
		commander_status_label.add_theme_font_size_override("font_size", 11)
		commander_status_label.add_theme_color_override("font_color", Color("62b4a9"))
		header_row.add_child(commander_status_label)

		commander_taunt_label = Label.new()
		commander_taunt_label.custom_minimum_size = Vector2(220.0, 0.0)
		commander_taunt_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
		commander_taunt_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		commander_taunt_label.add_theme_font_size_override("font_size", 13)
		commander_taunt_label.add_theme_color_override("font_color", Color("f4f1e8"))
		commander_taunt_label.text = "Memeriksa situasi arena dan catatan pertarungan..."
		bubble_content.add_child(commander_taunt_label)
		return

	commander_bubble.custom_minimum_size = Vector2(310.0, 140.0)
	commander_bubble.size = Vector2(310.0, 140.0)
	add_child(commander_bubble)

	var fallback_panel := PanelContainer.new()
	fallback_panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	fallback_panel.custom_minimum_size = Vector2(286.0, 0.0)
	fallback_panel.position = Vector2.ZERO
	fallback_panel.add_theme_stylebox_override("panel", _cloud_bubble_style())
	commander_bubble.add_child(fallback_panel)
	commander_cloud_panel = fallback_panel

	var bubble_content := VBoxContainer.new()
	bubble_content.mouse_filter = Control.MOUSE_FILTER_IGNORE
	bubble_content.add_theme_constant_override("separation", 6)
	fallback_panel.add_child(bubble_content)

	var header_row := HBoxContainer.new()
	header_row.mouse_filter = Control.MOUSE_FILTER_IGNORE
	header_row.add_theme_constant_override("separation", 8)
	bubble_content.add_child(header_row)

	var speaker_label := Label.new()
	speaker_label.text = "COMMANDER"
	speaker_label.add_theme_font_size_override("font_size", 12)
	speaker_label.add_theme_color_override("font_color", Color("e6ad62"))
	header_row.add_child(speaker_label)

	commander_status_label = Label.new()
	commander_status_label.text = "Menganalisis..."
	commander_status_label.add_theme_font_size_override("font_size", 11)
	commander_status_label.add_theme_color_override("font_color", Color("62b4a9"))
	header_row.add_child(commander_status_label)

	commander_taunt_label = Label.new()
	commander_taunt_label.custom_minimum_size = Vector2(250.0, 0.0)
	commander_taunt_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	commander_taunt_label.add_theme_font_size_override("font_size", 14)
	commander_taunt_label.add_theme_color_override("font_color", Color("f4f1e8"))
	commander_taunt_label.text = "Memeriksa situasi arena dan catatan pertarungan..."
	bubble_content.add_child(commander_taunt_label)

func _position_commander_bubble() -> void:
	if not is_instance_valid(commander_bubble) or not is_instance_valid(commander_cloud_panel):
		return
	var panel := $CenterContainer/PanelContainer as Control
	var vp_size := get_viewport().get_visible_rect().size
	var cloud_size := commander_bubble.size
	if commander_cloud_panel is PanelContainer:
		cloud_size = commander_cloud_panel.get_combined_minimum_size()
		commander_cloud_panel.size = cloud_size
	var target_x := maxf(10.0, panel.position.x - cloud_size.x - 10.0)
	if target_x + cloud_size.x > vp_size.x - 20.0:
		target_x = 10.0
	_bubble_base_y = clampf(panel.position.y + 30.0, 28.0, maxf(28.0, vp_size.y - cloud_size.y - 30.0))
	commander_bubble.position = Vector2(target_x, _bubble_base_y)

func _cloud_bubble_style() -> StyleBoxFlat:
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0.082, 0.125, 0.141, 0.94)
	style.border_color = Color("62b4a9")
	style.set_border_width_all(2)
	style.set_corner_radius_all(18)
	style.content_margin_left = 16.0
	style.content_margin_right = 16.0
	style.content_margin_top = 12.0
	style.content_margin_bottom = 12.0
	style.shadow_color = Color(0.0, 0.0, 0.0, 0.45)
	style.shadow_size = 8
	style.shadow_offset = Vector2(0, 4)
	return style

func _cloud_puff_style(radius: int) -> StyleBoxFlat:
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0.082, 0.125, 0.141, 0.94)
	style.border_color = Color("62b4a9")
	style.set_border_width_all(2)
	style.set_corner_radius_all(radius)
	return style

func _run_mock_commander() -> void:
	game_state.commander_overrides = {}
	_on_commander_command_ready("Pertandingan dimulai. Gunakan strategi default dengan hati-hati.")

func _on_commander_command_ready(taunt: String) -> void:
	if commander_ready_received:
		return
	commander_ready_received = true
	if not _commander_used_fallback:
		commander_status_label.text = "Siap"
		commander_status_label.add_theme_color_override("font_color", Color("6b9c62"))
	commander_taunt_label.text = taunt.strip_edges() if not taunt.strip_edges().is_empty() else "Komandan siap."
	call_deferred("_position_commander_bubble")
	if is_instance_valid(commander_fallback_timer):
		commander_fallback_timer.stop()
	if is_instance_valid(start_button):
		start_button.disabled = false

func _on_commander_fallback() -> void:
	if commander_ready_received:
		return
	_commander_used_fallback = true
	game_state.commander_overrides = {}
	commander_status_label.text = "FALLBACK"
	commander_status_label.add_theme_color_override("font_color", Color("e6ad62"))
	_on_commander_command_ready("Koneksi Komandan gagal. Arena memakai konfigurasi default Tahap 4.")

func _on_start_battle_pressed() -> void:
	game_state.call("start_ai_planning_stage", self)
	queue_free()

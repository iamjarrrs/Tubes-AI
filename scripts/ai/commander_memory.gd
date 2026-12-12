class_name CommanderMemory
extends RefCounted

const MEMORY_PATH := "user://commander_memory.json"
const MAX_ENTRIES := 5

## Membaca pelajaran terbaru; fallback kosong menjaga Commander tetap berjalan saat memory belum tersedia.
static func read_entries() -> Array[String]:
	var entries: Array[String] = []
	if not FileAccess.file_exists(MEMORY_PATH):
		return entries

	var file := FileAccess.open(MEMORY_PATH, FileAccess.READ)
	if file == null:
		return entries

	var parser := JSON.new()
	var parse_error := parser.parse(file.get_as_text())
	file.close()
	if parse_error != OK or not parser.data is Array:
		return entries

	for value in parser.data:
		if value is String:
			entries.append(value)
	while entries.size() > MAX_ENTRIES:
		entries.pop_front()
	return entries
## Menyimpan refleksi baru dengan FIFO agar pengalaman episodik Tahap 5 tetap ringkas dan konsisten.
static func append_entry(sentence: String) -> void:
	var cleaned_sentence := sentence.strip_edges()
	if cleaned_sentence.is_empty():
		return

	var entries := read_entries()
	entries.append(cleaned_sentence)
	while entries.size() > MAX_ENTRIES:
		entries.pop_front()

	var file := FileAccess.open(MEMORY_PATH, FileAccess.WRITE)
	if file == null:
		push_error("Unable to write Commander memory: %s" % FileAccess.get_open_error())
		return
	file.store_string(JSON.stringify(entries, "\t"))
	file.close()
## Mengosongkan memory persisten agar pengujian dan reset sesi Commander dapat dimulai bersih.
static func clear_memory() -> void:
	var file := FileAccess.open(MEMORY_PATH, FileAccess.WRITE)
	if file == null:
		push_error("Unable to clear Commander memory: %s" % FileAccess.get_open_error())
		return
	file.store_string("[]")
	file.close()

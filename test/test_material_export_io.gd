extends GutTest

var output_dir : String

func before_each() -> void:
	output_dir = "user://export-io-%d-%d" % [OS.get_process_id(), Time.get_ticks_usec()]
	assert_eq(DirAccess.make_dir_absolute(output_dir), OK)

func after_each() -> void:
	var output_file := output_dir.path_join("material.png")
	if FileAccess.file_exists(output_file) or DirAccess.dir_exists_absolute(output_file):
		assert_eq(DirAccess.remove_absolute(output_file), OK)
	assert_eq(DirAccess.remove_absolute(output_dir), OK)

func test_export_traversal_visits_generators_in_order_without_timer_children() -> void:
	var graph := MMGenBase.new()
	autofree(graph)
	var first := MMGenBase.new()
	first.name = "First"
	graph.add_child(first)
	var imported := MMGenBase.new()
	imported.name = "Imported"
	graph.add_child(imported)
	imported.add_child(Timer.new())
	var nested := MMGenBase.new()
	nested.name = "Nested"
	imported.add_child(nested)
	var stack : Array[MMGenBase] = [graph]
	var order : Array[String] = []
	while not stack.is_empty():
		var node : MMGenBase = stack.pop_back()
		if node != graph:
			order.append(node.name)
		MMGenBase.append_generator_children(stack, node)
	assert_eq(order, ["Imported", "Nested", "First"])

func test_exported_png_retains_luminance_and_alpha() -> void:
	var path := output_dir.path_join("material.png")
	var image := Image.create_from_data(2, 1, false, Image.FORMAT_LA8, PackedByteArray([37, 91, 214, 255]))
	assert_eq(MMTexture.save_image_to_file(image, path), OK)
	var decoded := Image.load_from_file(path)
	assert_not_null(decoded)
	if decoded != null:
		assert_eq(decoded.get_data(), PackedByteArray([37, 37, 37, 91, 214, 214, 214, 255]))

func test_png_export_propagates_destination_open_failure() -> void:
	var path := output_dir.path_join("material.png")
	assert_eq(DirAccess.make_dir_absolute(path), OK)
	var image := Image.create_from_data(1, 1, false, Image.FORMAT_RGBA8, PackedByteArray([18, 99, 201, 255]))
	assert_ne(MMTexture.save_image_to_file(image, path), OK)
	assert_true(DirAccess.dir_exists_absolute(path))

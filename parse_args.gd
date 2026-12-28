extends Node

func finish(status : Error) -> void:
	await mm_renderer.stop_rendering_thread()
	get_tree().quit(status)

static func name_to_lower(s : String) -> String:
	s = s.strip_edges()
	s = s.to_lower()
	s = s.replace(" ", "_")
	s = s.remove_chars("()/\"")
	return s

func export_files(files, output_dir, target, target_file, image_size) -> Error:
	if files.is_empty():
		push_error("No materials to export.")
		return ERR_DOES_NOT_EXIST
	var website_materials : Array = []
	var export_list : PackedStringArray = PackedStringArray()
	for f : String in files:
		var basename : String = f.get_file().get_basename()
		var mat_name : String = f.get_file().get_basename()
		var mat_author : String = "unknown"
		var gen = await mm_loader.load_gen(f)
		var from_website : bool = false
		if gen == null and f.begins_with("website:"):
			var asset_index = f.right(-8).to_int()
			basename = "website_"+str(asset_index)
			var http_request : HTTPRequest = HTTPRequest.new()
			add_child(http_request)
			var error : Error
			var data : String
			var json : JSON
			if website_materials.is_empty():
				error = http_request.request(MMPaths.WEBSITE_ADDRESS+"/api/getMaterials")
				if error == OK:
					data = ( await http_request.request_completed )[3].get_string_from_utf8()
					json = JSON.new()
					if json.parse(data) == OK and json.get_data() is Array:
						website_materials = json.get_data()
			for m in website_materials:
				if int(m.id) == asset_index:
					mat_name = m.name
					mat_author = m.author
					break
			error = http_request.request(MMPaths.WEBSITE_ADDRESS+"/api/getMaterial?id="+str(asset_index))
			if error != OK:
				http_request.queue_free()
				push_error("Cannot request material %s: %s" % [f, error_string(error)])
				return error
			data = ( await http_request.request_completed )[3].get_string_from_utf8()
			http_request.queue_free()
			json = JSON.new()
			if json.parse(data) != OK or not json.data is Dictionary:
				push_error("Invalid material response for %s." % f)
				return ERR_INVALID_DATA
			var parse_result : Dictionary = json.data
			if json.parse(parse_result.json) == OK and json.data is Dictionary:
				gen = await mm_loader.create_gen(json.data)
			else:
				push_error("Failed to download asset %d." % asset_index)
				return ERR_INVALID_DATA
			from_website = true
		if gen == null:
			push_error("Cannot load material: " + f)
			return ERR_CANT_OPEN
		var export_name := String(target_file).replace("%f", basename).replace("%N", mat_name).replace("%A", mat_author)
		export_name = export_name.replace("%n", name_to_lower(mat_name)).replace("%a", name_to_lower(mat_author))
		var prefix : String = output_dir.path_join(export_name)
		add_child(gen)
		var status := await export_graph(gen, f, prefix, target, image_size)
		gen.queue_free()
		# The graph must leave the scene before its device is shut down.
		await get_tree().process_frame
		if status != OK:
			push_error("Could not export '%s': %s" % [f, error_string(status)])
			return status
		if from_website:
			export_list.append("\""+prefix.get_file()+"\": \""+mat_name+","+mat_author+"\"")
		print("Done")
	if not export_list.is_empty():
		print(",\n".join(export_list))
	return OK

func export_graph(graph : MMGenBase, file : String, prefix : String, target : String, image_size : int) -> Error:
	var exported := false
	var stack : Array[MMGenBase] = [graph]
	while not stack.is_empty():
		var node : MMGenBase = stack.pop_back()
		MMGenBase.append_generator_children(stack, node)
		var status : Error
		if node is MMGenMaterial:
			var profile := target
			var profiles : Array = node.get_export_profiles()
			if target not in profiles:
				profile = ""
				var best_similarity := 0.0
				for candidate : String in profiles:
					var similarity := candidate.similarity(target)
					if similarity > best_similarity:
						best_similarity = similarity
						profile = candidate
				if profile.is_empty():
					push_error("Unknown export target: " + target)
					return ERR_INVALID_PARAMETER
				print("Using target ", profile, " (and not ", target, ")")
			print("Exporting Material %s to %s..." % [file.get_file(), prefix])
			status = await node.export_material(prefix, profile, image_size, true, true)
		elif node is MMGenExport:
			print("Saving additional export %s" % node.interpret_file_name(node.parameters.suffix, prefix.get_base_dir()))
			status = await node.export_material(prefix, target, image_size, true)
		else:
			continue
		if status != OK:
			return status
		exported = true
	return OK if exported else ERR_UNCONFIGURED

func _ready():
	var startup := await mm_renderer.wait_for_rendering_device()
	if startup != OK:
		push_error("Cannot initialize the Material Maker rendering device: " + error_string(startup))
		await finish(startup)
		return
	print("Material Maker rendering device ready.")
	RenderingServer.set_default_clear_color(Color.BLACK)
	var args : PackedStringArray = OS.get_cmdline_args()
	if ("--export" in args) or ("--export-material" in args):
		print("Exporting...")
		var image_size : int = 2048
		var dir : DirAccess = DirAccess.open(".")
		print("Current dir: ", dir.get_current_dir())
		var target : String = "Godot/Godot 4 Standard"
		#TODO: fix this
		var output_dir : String = dir.get_current_dir()
		var output_file : String = "%f"
		var files : Array[String] = []
		var i := 1
		while i < args.size():
			if args[i] in ["-t", "--target", "-o", "--output-dir", "--output-file", "--size"] and i + 1 >= args.size():
				push_error("Missing value for " + args[i])
				await finish(ERR_INVALID_PARAMETER)
				return
			match args[i]:
				"-t", "--target":
					i += 1
					target = args[i]
				"-o", "--output-dir":
					i += 1
					output_dir = args[i]
				"--output-file":
					i += 1
					output_file = args[i]
				"--size":
					i += 1
					if not args[i].is_valid_int() or int(args[i]) < 0:
						push_error("Incorrect export size: " + args[i])
						await finish(ERR_INVALID_PARAMETER)
						return
					image_size = int(args[i])
				_:
					files.push_back(args[i])
			i += 1
		print("Output dir: ", output_dir)
		if not dir.dir_exists(output_dir):
			var status := dir.make_dir(output_dir)
			if status != OK:
				push_error("Cannot create export directory '%s': %s" % [output_dir, error_string(status)])
				await finish(status)
				return
		var expanded_files = []
		for f : String in files:
			var basedir : String = f.get_base_dir()
			if basedir == "":
				basedir = "."
			var basename : String = f.get_file()
			if basename.find("*") != -1:
				basename = basename.replace("*", ".*")
				dir = DirAccess.open(basedir)
				if dir != null:
					var regex : RegEx = RegEx.new()
					regex.compile("^"+basename+"$")
					dir.list_dir_begin() # TODOGODOT4 fill missing arguments https://github.com/godotengine/godot/pull/40547
					var file_name = dir.get_next()
					while file_name != "":
						if regex.search(file_name) and file_name.get_extension() == "ptex":
							expanded_files.push_back(basedir+"/"+file_name)
						file_name = dir.get_next()
			elif f.begins_with("website:"):
				for m : String in f.right(-8).split(","):
					var index_range : PackedStringArray = m.split("-")
					match index_range.size():
						1:
							if m.is_valid_int():
								expanded_files.push_back("website:"+m)
						2:
							if index_range[0].is_valid_int() and index_range[1].is_valid_int():
								for mi in range(index_range[0].to_int(), index_range[1].to_int()+1):
									expanded_files.push_back("website:"+str(mi))
			else:
				expanded_files.push_back(f)
		if not mm_renderer.begin_export():
			await finish(ERR_BUSY)
			return
		var status := await export_files(expanded_files, output_dir, target, output_file, image_size)
		mm_renderer.end_export()
		await finish(status)
	else:
		var no_logo : bool = ( args.find("--no-splash") != -1 )
		var scene : PackedScene
		if no_logo:
			scene = load("res://material_maker/main_window.tscn")
		else:
			scene = load("res://splash_screen/splash_screen.tscn")
		await get_tree().process_frame
		get_tree().change_scene_to_packed(scene)

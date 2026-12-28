class_name MMRenderingPipeline
extends MMPipeline


var index_count : int = 0
var cull_mode : RenderingDevice.PolygonCullMode = RenderingDevice.POLYGON_CULL_BACK


func create_framebuffer(rd : RenderingDevice, texture_rid : RID, depth_rid : RID = RID()) -> RID:
	var framebuffer_textures : Array[RID] = [ texture_rid ]
	if depth_rid.is_valid():
		framebuffer_textures.append(depth_rid)
	var framebuffer : RID
	framebuffer = rd.framebuffer_create(framebuffer_textures)
	if not rd.framebuffer_is_valid(framebuffer):
		print("Framebuffer is invalid")
	return framebuffer

func bind_buffer_uniforms(rd : RenderingDevice, draw_list : int, shader : RID, buffers : Array[PackedByteArray], set : int, rids : RIDs):
	var uniform_set : RID = rd.uniform_set_create(create_buffers_uniform_list(rd, buffers, rids), shader, set)
	#rids.add(uniform_set, "uniform_set")
	rd.draw_list_bind_uniform_set(draw_list, uniform_set, set)

func draw_list_extra_setup(rd : RenderingDevice, draw_list : int, shader : RID, rids : RIDs):
	pass

func set_shader(vertex_source : String, fragment_source : String, replaces : Dictionary = {}) -> bool:
	replaces["@DECLARATIONS"] = get_uniform_declarations()+"\n"+get_input_texture_declarations()
	var rd : RenderingDevice = mm_renderer.rendering_device
	return rd != null and replace_shader(do_compile_shader(rd, { vertex=vertex_source, fragment=fragment_source }, replaces))

func in_thread_render(size : Vector2i, texture_type : int, target_texture : MMTexture, with_depth : bool = false) -> bool:
	var rd : RenderingDevice = mm_renderer.rendering_device
	var shader := current_shader()
	if not shader.is_valid():
		return false
	var rids : RIDs = RIDs.new()
	
	var target_texture_id : RID = create_output_texture(rd, size, texture_type, true)
	if not target_texture_id.is_valid():
		return false
	var depth_texture_id : RID
	if with_depth:
		depth_texture_id = create_depth_texture(rd, size)
		if not depth_texture_id.is_valid():
			rd.free_rid(target_texture_id)
			return false
	var framebuffer : RID = create_framebuffer(rd, target_texture_id, depth_texture_id)
	if not framebuffer.is_valid():
		free_render_targets(rd, rids, target_texture_id, depth_texture_id)
		return false
	rids.add(framebuffer, "framebuffer")

	var blend : RDPipelineColorBlendState = RDPipelineColorBlendState.new()
	blend.attachments.push_back(RDPipelineColorBlendStateAttachment.new())
	var rasterization_state = RDPipelineRasterizationState.new()
	rasterization_state.cull_mode = cull_mode
	var depth_stencil_state = RDPipelineDepthStencilState.new()
	depth_stencil_state.enable_depth_test = true
	depth_stencil_state.depth_compare_operator = RenderingDevice.COMPARE_OP_LESS_OR_EQUAL
	depth_stencil_state.enable_depth_write = true
	var pipeline : RID = rd.render_pipeline_create(
		shader,
		rd.framebuffer_get_format(framebuffer),
		-1,
		RenderingDevice.RENDER_PRIMITIVE_TRIANGLES,
		rasterization_state,
		RDPipelineMultisampleState.new(),
		depth_stencil_state,
		blend
	)
	if not rd.render_pipeline_is_valid(pipeline):
		free_render_targets(rd, rids, target_texture_id, depth_texture_id)
		return false
	rids.add(pipeline, "pipeline")
	
	var uniform_set_1 : RID = RID()
	if parameter_values.size() > 0:
		uniform_set_1 = get_parameter_uniforms(rd, shader, rids)
		if not uniform_set_1.is_valid():
			free_render_targets(rd, rids, target_texture_id, depth_texture_id)
			return false

	var uniform_set_2 : RID = get_texture_uniforms(rd, shader, rids)
	if not input_textures.is_empty() and not uniform_set_2.is_valid():
		free_render_targets(rd, rids, target_texture_id, depth_texture_id)
		return false

	var clear_colors := PackedColorArray([Color(0, 0, 0, 0), Color(0, 0, 0, 0), Color(0, 0, 0, 0), Color(0, 0, 0, 0)])
	var draw_flags : int = RenderingDevice.DRAW_CLEAR_COLOR_ALL | RenderingDevice.DRAW_IGNORE_COLOR_ALL | RenderingDevice.DRAW_CLEAR_DEPTH | RenderingDevice.DRAW_IGNORE_DEPTH
	var draw_list := rd.draw_list_begin(framebuffer, draw_flags, clear_colors, 1.0, 0)
	rd.draw_list_bind_render_pipeline(draw_list, pipeline)
	
	if uniform_set_1.is_valid():
		rd.draw_list_bind_uniform_set(draw_list, uniform_set_1, 1)
	if uniform_set_2.is_valid():
		rd.draw_list_bind_uniform_set(draw_list, uniform_set_2, 2)
	
	draw_list_extra_setup(rd, draw_list, shader, rids)
	
	rd.draw_list_draw(draw_list, index_count == 0, 1, index_count)
	rd.draw_list_end()
	rd.submit()
	rd.sync()
	
	var texture_type_struct : Dictionary = TEXTURE_TYPE[texture_type]
	target_texture.set_texture_rid(target_texture_id, size, texture_type_struct.data_format, rd)
	
	free_render_targets(rd, rids, RID(), depth_texture_id)
	return true

func free_render_targets(rd : RenderingDevice, rids : RIDs, color : RID, depth : RID) -> void:
	rids.free_rids(rd)
	if color.is_valid():
		rd.free_rid(color)
	if depth.is_valid():
		rd.free_rid(depth)

func render(size : Vector2i, texture_type : int, target_texture : MMTexture, with_depth : bool = false) -> bool:
	return (await mm_renderer.thread_run(self.in_thread_render, [size, texture_type, target_texture, with_depth])) == true

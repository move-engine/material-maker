@tool
extends Node

var common_shader : String

var global_parameters : Dictionary = {}


const total_renderers = 1
var free_renderers = []

var max_renderers : int = 1
var renderers_enabled : bool = true
var max_viewport_size : int = 2048

var max_buffer_size = 0

var shader_error_handler


signal free_renderer()
signal free_rendering_device


func _ready() -> void:
	shader_error_handler = load("res://addons/material_maker/engine/shader_error_handler.gd").new()
	common_shader = "varying float elapsed_time;\nvoid vertex() {\n\telapsed_time = TIME;\n}\n"
	common_shader += preload("res://addons/material_maker/shader_functions.tres").text
	for i in total_renderers:
		var renderer = preload("res://addons/material_maker/engine/renderer.tscn").instantiate()
		add_child(renderer)
		free_renderers.append(renderer)
	initialize_rendering_thread()
	
# Global parameters

func get_global_parameters():
	return global_parameters.keys()

func get_global_parameter(n : String):
	if global_parameters.has(n):
		return global_parameters[n]
	else:
		return null

func set_global_parameter(n : String, value):
	global_parameters[n] = value
	mm_deps.dependency_update("mm_global_"+n, value)

func get_global_parameter_declaration(n : String) -> String:
	if global_parameters.has(n):
		return "uniform float mm_global_"+n+" = "+str(global_parameters[n])
	return ""

# General_purpose shader functions

func generate_shader(src_code : MMGenBase.ShaderCode) -> String:
	var code
	code = "shader_type canvas_item;\n"
	code += "render_mode blend_disabled, unshaded;\n"
	code += common_shader
	code += "\n"
	code += src_code.get_globals_string()
	var shader_code = ""
	shader_code += src_code.uniforms_as_strings()
	shader_code += "\n"
	if src_code.defs != "":
		shader_code += src_code.defs
		shader_code += "\n"
	shader_code += "\nuniform float mm_chunk_size = 1.0;\n"
	shader_code += "\nuniform vec2 mm_chunk_offset = vec2(0.0);\n"
	shader_code += "\nuniform float variation = 0.0;\n"
	shader_code += "\nvoid fragment() {\n"
	shader_code += "float _seed_variation_ = variation;\n"
	shader_code += "vec4 _controlled_variation_ = vec4(0.0);\n"
	shader_code += "vec2 uv = mm_chunk_offset+mm_chunk_size*UV;\n"
	if src_code.code != "":
		shader_code += src_code.code
		shader_code += "\n"
	if src_code.output_values.has("rgba"):
		shader_code += "COLOR = "+src_code.output_values.rgba+";\n"
	else:
		shader_code += "COLOR = vec4(1.0, 0.0, 0.0, 1.0);\n"
	shader_code += "}\n"
	#print("GENERATED SHADER:\n"+shader_code)
	code += shader_code
	return code

# Renderer request and management
func enable_renderers(b : bool) -> void:
	if b != renderers_enabled:
		renderers_enabled = b
		if renderers_enabled:
			free_renderer.emit()
			free_rendering_device.emit()

func request(object : Object) -> Object:
	while !renderers_enabled or free_renderers.size() <= total_renderers - max_renderers:
		await self.free_renderer
	if ! is_instance_valid(object) or ! object.is_inside_tree():
		return null
	var renderer = free_renderers.pop_back()
	return renderer.request(object)

func release(renderer : Object) -> void:
	free_renderers.append(renderer)
	free_renderer.emit()


# rendering thread

class RenderJob:
	extends RefCounted
	signal completed
	var callback : Callable
	var arguments : Array
	var result : Variant

signal device_initialized
signal worker_idle
signal worker_exited
signal renderer_stopped
signal exports_drained

var rendering_device : RenderingDevice
var rendering_device_user = null
var _rendering_thread : Thread
var _worker_mutex := Mutex.new()
var _worker_wakeup := Semaphore.new()
# The mutex protects only the mailbox. The worker never calls into a job with it held.
var _pending_job : RenderJob
var _retired_rids : Array[RID] = []
var _accept_retirements := false
var _worker_should_stop := false
# Main-thread state.
var _startup_result : Error = ERR_BUSY
var _startup_pending := true
var _accept_jobs := false
var _job_active := false
var _stopping := false
var _accept_exports := true
var _active_exports := 0

func initialize_rendering_thread() -> void:
	_rendering_thread = Thread.new()
	var status := _rendering_thread.start(_worker_loop, Thread.PRIORITY_HIGH)
	if status != OK:
		_rendering_thread = null
		_startup_result = status
		_startup_pending = false
		device_initialized.emit()

func _worker_loop() -> void:
	var device := RenderingServer.create_local_rendering_device()
	_finish_initialization.call_deferred(device)
	if device == null:
		return

	while true:
		_worker_wakeup.wait()
		_worker_mutex.lock()
		var job := _pending_job
		_pending_job = null
		var retired := _retired_rids
		_retired_rids = []
		var stopping := _worker_should_stop
		_worker_mutex.unlock()

		if job != null:
			job.result = job.callback.callv(job.arguments)
			# Dropping either reference can enqueue more retirements.
			job.callback = Callable()
			job.arguments = []
		for rid in retired:
			device.free_rid(rid)
		if job != null:
			_finish_job.call_deferred(job)
		if stopping:
			device.free()
			worker_exited.emit.call_deferred()
			return

func _finish_initialization(device : RenderingDevice) -> void:
	if device == null:
		_startup_result = ERR_CANT_CREATE
		_rendering_thread.wait_to_finish()
		_rendering_thread = null
	else:
		rendering_device = device
		_worker_mutex.lock()
		_accept_retirements = true
		_worker_mutex.unlock()
		_accept_jobs = true
		_startup_result = OK
	_startup_pending = false
	device_initialized.emit()

func wait_for_rendering_device() -> Error:
	if _startup_pending:
		await device_initialized
	return _startup_result

func thread_run(callback : Callable, arguments : Array = []) -> Variant:
	while _accept_jobs and _job_active:
		await worker_idle
	if not _accept_jobs:
		return null
	var job := RenderJob.new()
	job.callback = callback
	job.arguments = arguments
	_job_active = true
	_worker_mutex.lock()
	_pending_job = job
	_worker_mutex.unlock()
	_worker_wakeup.post()
	await job.completed
	return job.result

func _finish_job(job : RenderJob) -> void:
	_job_active = false
	job.completed.emit()
	worker_idle.emit()

# Only the handle crosses the queue. PREDELETE must not suspend or retain its object.
func retire_rid(rid : RID) -> void:
	if not rid.is_valid():
		return
	_worker_mutex.lock()
	if _accept_retirements:
		var wake := _retired_rids.is_empty()
		_retired_rids.append(rid)
		if wake:
			_worker_wakeup.post()
	_worker_mutex.unlock()

func begin_export() -> bool:
	if not _accept_exports or not _accept_jobs:
		return false
	_active_exports += 1
	return true

func end_export() -> void:
	_active_exports -= 1
	if _active_exports == 0:
		exports_drained.emit()

func save_auto_export(texture : MMTexture, path : String) -> void:
	if not begin_export():
		return
	var status := await texture.save_to_file(path)
	if status != OK:
		push_error("Cannot write file '%s': %s" % [path, error_string(status)])
	end_export()

func close_export_admission() -> void:
	_accept_exports = false

func reopen_export_admission() -> void:
	if not _stopping and _accept_jobs:
		_accept_exports = true

func drain_exports() -> void:
	while _active_exports != 0:
		await exports_drained

func stop_rendering_thread() -> void:
	if _stopping:
		await renderer_stopped
		return
	if _rendering_thread == null:
		return
	_stopping = true
	close_export_admission()
	await wait_for_rendering_device()
	await drain_exports()
	_accept_jobs = false
	free_rendering_device.emit()
	while _job_active:
		await worker_idle
	while rendering_device_user != null:
		await free_rendering_device
	if _rendering_thread != null:
		rendering_device = null
		_worker_mutex.lock()
		_accept_retirements = false
		_worker_should_stop = true
		_worker_mutex.unlock()
		_worker_wakeup.post()
		await worker_exited
		_rendering_thread.wait_to_finish()
		_rendering_thread = null
	_stopping = false
	renderer_stopped.emit()

func request_rendering_device(user) -> RenderingDevice:
	if (await wait_for_rendering_device()) != OK:
		return null
	while _accept_jobs and (not renderers_enabled or rendering_device_user != null):
		await free_rendering_device
	if not _accept_jobs:
		return null
	rendering_device_user = user
	return rendering_device

func release_rendering_device(user) -> void:
	if rendering_device_user != user:
		push_error("Release rendering device with incorrect user.")
		return
	rendering_device_user = null
	free_rendering_device.emit()

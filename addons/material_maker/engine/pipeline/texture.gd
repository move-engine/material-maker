extends RefCounted
class_name MMTexture


# Local rendering device state belongs to the renderer worker.
var rid : RID
var texture_size : Vector2i
var texture_format : RenderingDevice.DataFormat
var _device : RenderingDevice

# A new source image replaces the worker's texture on its next use.
var _mutex := Mutex.new()
var texture : Texture2D = ImageTexture.new()
var _pending_image : Image
var _has_pending_image := false
var _needs_readback := false
var _revision := 0
var _size := Vector2i.ZERO
var _error : Error = OK

func _notification(what : int) -> void:
	if what == NOTIFICATION_PREDELETE and rid.is_valid() and is_instance_valid(mm_renderer):
		mm_renderer.retire_rid(rid)

func set_error(error : Error) -> void:
	_set_source(ImageTexture.new(), null, error)

func set_image(image : Image) -> void:
	if image == null or image.is_empty():
		_set_source(ImageTexture.new(), null, OK)
		return
	match image.get_format():
		Image.FORMAT_L8, Image.FORMAT_LA8, Image.FORMAT_RGB8:
			# Preserve luminance replication and alpha without promoting 8-bit samples.
			image.convert(Image.FORMAT_RGBA8)
		Image.FORMAT_RGBA8, Image.FORMAT_RF, Image.FORMAT_RGBAF, Image.FORMAT_RH, Image.FORMAT_RGBAH, Image.FORMAT_DXT1, Image.FORMAT_DXT3, Image.FORMAT_DXT5:
			pass
		_:
			if image.is_compressed():
				var status := image.decompress()
				if status != OK:
					set_error(status)
					return
			image.convert(Image.FORMAT_RGBAF)
	_set_source(ImageTexture.create_from_image(image), image, OK)

func set_texture(new_texture : ImageTexture) -> void:
	var image := new_texture.get_image()
	if image == null or image.is_empty() or image.get_format() in [Image.FORMAT_RGBA8, Image.FORMAT_RF, Image.FORMAT_RGBAF, Image.FORMAT_RH, Image.FORMAT_RGBAH, Image.FORMAT_DXT1, Image.FORMAT_DXT3, Image.FORMAT_DXT5]:
		_set_source(new_texture, image, OK)
	else:
		set_image(image)

func _set_source(new_texture : ImageTexture, image : Image, error : Error) -> void:
	_mutex.lock()
	texture = new_texture
	_pending_image = image
	_has_pending_image = true
	_needs_readback = false
	_revision += 1
	_size = image.get_size() if image != null else Vector2i.ZERO
	_error = error
	_mutex.unlock()

func get_texture_rid(device : RenderingDevice) -> RID:
	_mutex.lock()
	var changed := _has_pending_image
	var image := _pending_image
	var error := _error
	_pending_image = null
	_has_pending_image = false
	_mutex.unlock()
	if changed and rid.is_valid():
		_device.free_rid(rid)
		rid = RID()
	if error != OK:
		return RID()
	if rid.is_valid():
		assert(device == _device)
		return rid
	if image == null or image.is_empty():
		image = Image.create(1, 1, false, Image.FORMAT_RH)
	match image.get_format():
		Image.FORMAT_RGBA8:
			texture_format = RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
		Image.FORMAT_RF:
			texture_format = RenderingDevice.DATA_FORMAT_R32_SFLOAT
		Image.FORMAT_RGBAF:
			texture_format = RenderingDevice.DATA_FORMAT_R32G32B32A32_SFLOAT
		Image.FORMAT_RH:
			texture_format = RenderingDevice.DATA_FORMAT_R16_SFLOAT
		Image.FORMAT_RGBAH:
			texture_format = RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT
		Image.FORMAT_DXT1:
			texture_format = RenderingDevice.DATA_FORMAT_BC1_RGBA_SRGB_BLOCK
		Image.FORMAT_DXT3:
			texture_format = RenderingDevice.DATA_FORMAT_BC2_SRGB_BLOCK
		Image.FORMAT_DXT5:
			texture_format = RenderingDevice.DATA_FORMAT_BC3_SRGB_BLOCK
	texture_size = image.get_size()
	var format := RDTextureFormat.new()
	format.width = texture_size.x
	format.height = texture_size.y
	format.format = texture_format
	format.usage_bits = RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT | RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	_device = device
	rid = device.texture_create(format, RDTextureView.new(), [image.get_data()])
	if not rid.is_valid():
		set_error(ERR_CANT_CREATE)
	return rid

func set_texture_rid(new_rid : RID, size : Vector2i, format : RenderingDevice.DataFormat, device : RenderingDevice) -> void:
	if new_rid != rid:
		if rid.is_valid():
			_device.free_rid(rid)
		rid = new_rid
		_device = device
		texture_size = size
		texture_format = format
	_mutex.lock()
	if not _has_pending_image:
		_needs_readback = true
		_revision += 1
		_size = size
		_error = OK
	_mutex.unlock()

func _readback() -> Array:
	_mutex.lock()
	var revision := _revision
	var update := _needs_readback
	_mutex.unlock()
	if not update:
		return []
	var byte_data := _device.texture_get_data(rid, 0)
	if byte_data.is_empty():
		set_error(ERR_CANT_OPEN)
		return []
	var image_format : Image.Format
	match texture_format:
		RenderingDevice.DATA_FORMAT_R32_SFLOAT:
			image_format = Image.FORMAT_RF
		RenderingDevice.DATA_FORMAT_R32G32B32A32_SFLOAT:
			image_format = Image.FORMAT_RGBAF
		RenderingDevice.DATA_FORMAT_R16_SFLOAT:
			image_format = Image.FORMAT_RH
		RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT:
			image_format = Image.FORMAT_RGBAH
		RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM:
			image_format = Image.FORMAT_RGBA8
		_:
			set_error(ERR_UNAVAILABLE)
			return []
	return [revision, Image.create_from_data(texture_size.x, texture_size.y, false, image_format, byte_data)]

func _apply_readback(revision : int, image : Image) -> void:
	var target : ImageTexture
	_mutex.lock()
	if _revision == revision and _needs_readback:
		target = texture as ImageTexture
		_needs_readback = false
	_mutex.unlock()
	if target != null:
		target.set_image(image)

# The painter already calls this from its worker callback.
func in_thread_get_texture() -> Texture2D:
	var result := _readback()
	if not result.is_empty():
		_apply_readback.call_deferred(result[0], result[1])
	return _current_texture()

func _current_texture() -> Texture2D:
	_mutex.lock()
	var current := texture
	_mutex.unlock()
	return current

func get_texture() -> Texture2D:
	_mutex.lock()
	var update := _needs_readback
	_mutex.unlock()
	if update:
		var result = await mm_renderer.thread_run(_readback)
		if result != null and not result.is_empty():
			_apply_readback(result[0], result[1])
	return _current_texture()

func get_width() -> int:
	_mutex.lock()
	var width := _size.x
	_mutex.unlock()
	return width

func get_height() -> int:
	_mutex.lock()
	var height := _size.y
	_mutex.unlock()
	return height

static func write_bytes(file_name : String, bytes : PackedByteArray) -> Error:
	var file := FileAccess.open(file_name, FileAccess.WRITE)
	if file == null:
		return FileAccess.get_open_error()
	var stored := file.store_buffer(bytes)
	var status := file.get_error()
	file.close()
	# A buffered write can fail at close even when store_buffer reports success.
	if status != OK:
		return status
	if not stored or FileAccess.get_size(file_name) != bytes.size():
		return ERR_FILE_CANT_WRITE
	return OK

static func save_image_to_file(image : Image, file_name : String) -> Error:
	if image == null or image.is_empty():
		return ERR_DOES_NOT_EXIST
	var bytes : PackedByteArray
	match file_name.get_extension():
		"png":
			image.convert(Image.FORMAT_RGBA8)
			bytes = image.save_png_to_buffer()
		"jpg":
			bytes = image.save_jpg_to_buffer(1.0)
		"webp":
			bytes = image.save_webp_to_buffer()
		"exr":
			bytes = image.save_exr_to_buffer(image.get_format() in [Image.FORMAT_RF, Image.FORMAT_RH])
		_:
			return ERR_FILE_UNRECOGNIZED
	if bytes.is_empty():
		return ERR_CANT_CREATE
	return write_bytes(file_name, bytes)

func save_to_file(file_name : String) -> Error:
	var current := await get_texture()
	_mutex.lock()
	var error := ERR_UNAVAILABLE if _needs_readback else _error
	_mutex.unlock()
	if error != OK:
		return error
	return save_image_to_file(current.get_image(), file_name)

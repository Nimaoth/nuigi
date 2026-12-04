## Optional SDL texture adapter for the Pixie SVG atlas.
import nuigi
import nuigi/images/svg
import nuigi/backend/sdl3/sdl3
export svg

{.push gcsafe, raises: [].}

type SdlSvgRender* = object
  svg*: SvgRender
  when defined(emscripten):
    renderer: Renderer
  else:
    device: GPUDevice

proc createSvgTexture(context: pointer, width, height: int): UiImageId {.nimcall.} =
  let r = cast[ptr SdlSvgRender](context)
  when defined(emscripten):
    let texture = createTexture(r.renderer, PIXELFORMAT_RGBA32, TEXTUREACCESS_STATIC,
      width.cint, height.cint)
  else:
    var info = GPUTextureCreateInfo(`type`: GPU_TEXTURETYPE_2D,
      format: GPU_TEXTUREFORMAT_R8G8B8A8_UNORM, usage: GPU_TEXTUREUSAGE_SAMPLER.uint32,
      width: width.uint32, height: height.uint32, layer_count_or_depth: 1,
      num_levels: 1, sample_count: GPU_SAMPLECOUNT_1)
    let texture = createGPUTexture(r.device, info.addr)
  if texture == nil:
    echo "Failed to create SVG texture: ", getError()
  cast[UiImageId](texture)

proc uploadSvgTexture(context: pointer, image: UiImageId, pixels: pointer,
    width, height: int): bool {.nimcall.} =
  let r = cast[ptr SdlSvgRender](context)
  when defined(emscripten):
    result = updateTexture(cast[Texture](image), nil,
      cast[ptr UncheckedArray[uint8]](pixels), (width * 4).cint)
    if not result:
      echo "Failed to upload SVG texture: ", getError()
  else:
    var info = GPUTransferBufferCreateInfo(usage: GPU_TRANSFERBUFFERUSAGE_UPLOAD,
      size: (width * height * 4).uint32)
    let transfer = createGPUTransferBuffer(r.device, info.addr)
    if transfer == nil:
      echo "Failed to allocate SVG transfer buffer: ", getError()
      return false
    defer: releaseGPUTransferBuffer(r.device, transfer)
    let mapped = mapGPUTransferBuffer(r.device, transfer, true)
    if mapped == nil:
      echo "Failed to map SVG transfer buffer: ", getError()
      return false
    copyMem(mapped, pixels, width * height * 4)
    unmapGPUTransferBuffer(r.device, transfer)
    let command = acquireGPUCommandBuffer(r.device)
    if command == nil:
      echo "Failed to acquire SVG upload command: ", getError()
      return false
    let copyPass = beginGPUCopyPass(command)
    if copyPass == nil:
      discard cancelGPUCommandBuffer(command)
      echo "Failed to begin SVG upload: ", getError()
      return false
    var source = GPUTextureTransferInfo(transfer_buffer: transfer,
      pixels_per_row: width.uint32, rows_per_layer: height.uint32)
    var target = GPUTextureRegion(texture: cast[GPUTexture](image),
      w: width.uint32, h: height.uint32, d: 1)
    uploadToGPUTexture(copyPass, source.addr, target.addr, false)
    endGPUCopyPass(copyPass)
    result = submitGPUCommandBuffer(command)
    if not result:
      echo "Failed to submit SVG upload: ", getError()

proc freeSvgTexture(context: pointer, image: UiImageId) {.nimcall.} =
  let r = cast[ptr SdlSvgRender](context)
  when defined(emscripten):
    destroyTexture(cast[Texture](image))
  else:
    releaseGPUTexture(r.device, cast[GPUTexture](image))

when defined(emscripten):
  proc init*(r: var SdlSvgRender, renderer: Renderer, pageSize = 1024) =
    r.renderer = renderer
    r.svg.init(createSvgTexture, uploadSvgTexture, freeSvgTexture, r.addr, pageSize)
else:
  proc init*(r: var SdlSvgRender, device: GPUDevice, pageSize = 1024) =
    r.device = device
    r.svg.init(createSvgTexture, uploadSvgTexture, freeSvgTexture, r.addr, pageSize)

proc install*(r: var SdlSvgRender, builder: var UiBuilder) =
  r.svg.install(builder)

proc deinit*(r: var SdlSvgRender) =
  r.svg.deinit()

{.pop.}

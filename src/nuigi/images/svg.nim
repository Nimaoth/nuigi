## Optional Pixie SVG provider. Importing nuigi alone does not depend on Pixie.
import std/[tables, hashes, math]
import pixie/fileformats/svg as pixieSvg
import pixie/common
import nuigi
import nuigi/core/vecmath

include nuigi/util/compat2

{.push gcsafe, raises: [].}

type
  SvgUploadTextureFn* = proc(userData: pointer, image: UiImageId,
    pixels: pointer, width, height: int): bool {.nimcall, gcsafe, raises: [].}
    ## Upload tightly packed premultiplied RGBA8 pixels, preserving the texture handle.

  SvgAtlasPage = object
    image: UiImageId
    pixels: seq[uint8]
    x, y, rowHeight: int

  SvgRender* = object
    pageSize: int
    createTexture: UiCreateCacheTextureFn
    uploadTexture: SvgUploadTextureFn
    freeTexture: UiFreeCacheTextureFn
    userData: pointer
    pages: seq[SvgAtlasPage]
    images: Table[(string, int, int), UiSvgImage]

proc init*(r: var SvgRender, createTexture: UiCreateCacheTextureFn,
    uploadTexture: SvgUploadTextureFn, freeTexture: UiFreeCacheTextureFn,
    userData: pointer, pageSize = 1024) =
  ## Fixed-size, append-only pages keep UVs and cached widget commands stable.
  ## Keep this object at a stable address after install; deinit before renderer teardown.
  assert r.pages.len == 0 and r.images.len == 0
  assert pageSize >= 3 and pageSize <= 8192
  assert createTexture != nil and uploadTexture != nil and freeTexture != nil
  r.pageSize = pageSize
  r.createTexture = createTexture
  r.uploadTexture = uploadTexture
  r.freeTexture = freeTexture
  r.userData = userData

proc deinit*(r: var SvgRender) =
  ## Clear builder widget caches before releasing the atlas.
  for page in r.pages:
    r.freeTexture(r.userData, page.image)
  r.pages.setLen(0)
  r.images.clear()

proc rasterize*(r: var SvgRender, source: string, width, height: int): UiSvgImage =
  if r.createTexture == nil or r.uploadTexture == nil or r.pageSize < 3:
    return UiSvgImage(error: "SVG renderer is not initialized")
  if width <= 0 or height <= 0 or width > r.pageSize - 2 or height > r.pageSize - 2:
    return UiSvgImage(error: "SVG dimensions exceed the atlas page or are not positive")
  let key = (source, width, height)
  if r.images.hasKey(key):
    return r.images.getOrQuit(key)
  try:
    let document = pixieSvg.parseSvg(source)
    if document.width <= 0 or document.height <= 0:
      return UiSvgImage(error: "SVG viewBox must have positive dimensions")
    let scale = min(width.float32 / document.width.float32,
      height.float32 / document.height.float32)
    let rasterWidth = max(1, min(width, int(round(document.width.float32 * scale))))
    let rasterHeight = max(1, min(height, int(round(document.height.float32 * scale))))
    let image = pixieSvg.newImage(pixieSvg.parseSvg(source, rasterWidth, rasterHeight))
    let packedWidth = width + 2
    let packedHeight = height + 2
    var pageIndex = -1
    var px, py: int
    for i in 0 ..< r.pages.len:
      let page = r.pages[i].addr
      var x = page.x
      var y = page.y
      if x + packedWidth > r.pageSize:
        x = 0
        y += page.rowHeight
      if y + packedHeight <= r.pageSize:
        pageIndex = i
        px = x
        py = y
        break
    if pageIndex < 0:
      let texture = r.createTexture(r.userData, r.pageSize, r.pageSize)
      if texture.uint64 == 0:
        return UiSvgImage(error: "Failed to allocate SVG atlas texture")
      pageIndex = r.pages.len
      r.pages.add SvgAtlasPage(image: texture,
        pixels: newSeq[uint8](r.pageSize * r.pageSize * 4))
    let page = r.pages[pageIndex].addr
    let imageX = px + 1 + (width - rasterWidth) div 2
    let imageY = py + 1 + (height - rasterHeight) div 2
    for y in 0 ..< rasterHeight:
      copyMem(page.pixels[((imageY + y) * r.pageSize + imageX) * 4].addr,
        image.data[y * rasterWidth].addr, rasterWidth * 4)
    if not r.uploadTexture(r.userData, page.image, page.pixels[0].addr,
        r.pageSize, r.pageSize):
      # Do not publish a region or advance packing after a failed upload.
      for y in 0 ..< packedHeight:
        zeroMem(page.pixels[((py + y) * r.pageSize + px) * 4].addr, packedWidth * 4)
      return UiSvgImage(error: "Failed to upload SVG atlas texture")
    if py != page.y:
      page.rowHeight = 0
    page.x = px + packedWidth
    page.y = py
    page.rowHeight = max(page.rowHeight, packedHeight)
    let inverseSize = 1.0'f32 / r.pageSize.float32
    result = UiSvgImage(imageId: page.image,
      uv0: vec2((px + 1).float32, (py + 1).float32) * inverseSize,
      uv1: vec2((px + 1 + width).float32, (py + 1 + height).float32) * inverseSize)
    r.images[key] = result
  except PixieError as e:
    result = UiSvgImage(error: e.msg)

proc rasterizeSvg(userData: pointer, source: string, width, height: int): UiSvgImage
    {.nimcall.} =
  cast[ptr SvgRender](userData)[].rasterize(source, width, height)

proc install*(r: var SvgRender, builder: var UiBuilder) =
  builder.clearWidgetCaches()
  builder.rasterizeSvgFn = rasterizeSvg
  builder.svgUserData = r.addr

{.pop.}

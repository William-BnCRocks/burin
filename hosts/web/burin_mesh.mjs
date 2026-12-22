// WebGL2 host for burin_mesh. Zig prepares every byte in a `host.Table`, and this
// file uploads those bytes and runs the passes.
const STAGES = ['casterVertex', 'casterFragment', 'surfaceVertex', 'surfaceFragment',
  'screenVertex', 'skyFragment', 'resolveFragment', 'depthFragment'];

/**
 * `memory` is the module's WebAssembly.Memory, and `table` is the address of its
 * `host.Table`. Create a new host after the browser restores a lost context.
 */
export function createMeshHost(gl, memory, table, { shadowSize = 2048 } = {}) {
  // Memory growth detaches earlier views, so look spans up again on every use.
  const span = index => {
    const [ptr, len] = new Uint32Array(memory.buffer, table + index * 8, 2);
    return new Uint8Array(memory.buffer, ptr, len);
  };
  const words = (bytes, Type = Uint32Array) => new Type(bytes.buffer, bytes.byteOffset, bytes.byteLength / 4);
  const FRAME = 0, INSTANCES = 1, BATCHES = 2, VERTICES = 3, ATTRIBUTES = 4, SHADERS = 5;

  const decoder = new TextDecoder();
  const source = Object.fromEntries(STAGES.map((name, i) => [name, decoder.decode(span(SHADERS + i))]));
  const passes = {
    caster: program(gl, source.casterVertex, source.casterFragment),
    surface: program(gl, source.surfaceVertex, source.surfaceFragment, { shadowMap: 0 }),
    sky: program(gl, source.screenVertex, source.skyFragment),
    resolve: program(gl, source.screenVertex, source.resolveFragment, { sceneColor: 0, sceneDepth: 1 }),
    depth: program(gl, source.screenVertex, source.depthFragment, { sceneDepth: 1 }),
  };

  const attributes = [];
  const fields = words(span(ATTRIBUTES));
  for (let i = 0; i < fields.length; i += 6) {
    const [location, components, format, stride, offset, perInstance] = fields.subarray(i, i + 6);
    attributes.push({ location, components, normalized: format === 1, stride, offset, perInstance,
      type: format === 1 ? gl.UNSIGNED_BYTE : gl.FLOAT });
  }
  const point = (a, base) => gl.vertexAttribPointer(a.location, a.components, a.type, a.normalized, a.stride, base * a.stride + a.offset);

  const vertices = gl.createBuffer();
  gl.bindBuffer(gl.ARRAY_BUFFER, vertices);
  gl.bufferData(gl.ARRAY_BUFFER, span(VERTICES), gl.STATIC_DRAW);
  const instances = gl.createBuffer();
  const empty = gl.createVertexArray();
  const slots = [];
  const shadow = target(gl, shadowSize, shadowSize);
  let scene = null;

  // WebGL2 has no base instance, so each batch keeps its own vertex array and
  // moves the instance pointers only when its range moves.
  function bindSlot(index, firstInstance) {
    let slot = slots[index];
    if (!slot) {
      slot = slots[index] = { vao: gl.createVertexArray(), first: -1 };
      gl.bindVertexArray(slot.vao);
      gl.bindBuffer(gl.ARRAY_BUFFER, vertices);
      for (const a of attributes) {
        gl.enableVertexAttribArray(a.location);
        if (a.perInstance) gl.vertexAttribDivisor(a.location, 1); else point(a, 0);
      }
    }
    gl.bindVertexArray(slot.vao);
    if (slot.first === firstInstance) return;
    gl.bindBuffer(gl.ARRAY_BUFFER, instances);
    for (const a of attributes) if (a.perInstance) point(a, firstInstance);
    slot.first = firstInstance;
  }
  function drawBatches(batches) {
    for (let i = 0; i < batches.length; i += 4) {
      bindSlot(i / 4, batches[i + 2]);
      gl.drawArraysInstanced(gl.TRIANGLES, batches[i], batches[i + 1], batches[i + 3]);
    }
  }
  function drawScreen() {
    gl.bindVertexArray(empty);
    gl.drawArrays(gl.TRIANGLES, 0, 3);
  }
  function bindTextures(first, second) {
    gl.activeTexture(gl.TEXTURE1);
    gl.bindTexture(gl.TEXTURE_2D, second);
    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, first);
  }

  /**
   * Draws the table's current frame over the whole `width` by `height` area of
   * `framebuffer`. Blending, depth testing, culling and scissoring are off afterwards,
   * and no texture, buffer or vertex array stays bound.
   */
  function draw(width, height, framebuffer = null) {
    if (scene?.width !== width || scene.height !== height) {
      // If this throws, the previous target stays usable.
      const next = target(gl, width, height, true);
      scene?.dispose();
      scene = next;
    }
    const frame = words(span(FRAME), Float32Array);
    const batches = words(span(BATCHES));
    const use = pass => {
      gl.useProgram(pass.program);
      gl.uniform4fv(pass.frame, frame);
    };
    gl.bindBuffer(gl.ARRAY_BUFFER, instances);
    gl.bufferData(gl.ARRAY_BUFFER, span(INSTANCES), gl.STREAM_DRAW);
    for (const state of [gl.BLEND, gl.CULL_FACE, gl.SCISSOR_TEST]) gl.disable(state);
    gl.colorMask(true, true, true, true);
    gl.depthMask(true);
    gl.enable(gl.DEPTH_TEST);
    gl.depthFunc(gl.LEQUAL);

    gl.bindFramebuffer(gl.FRAMEBUFFER, shadow.framebuffer);
    gl.viewport(0, 0, shadowSize, shadowSize);
    gl.clearBufferfv(gl.DEPTH, 0, [1]);
    gl.enable(gl.POLYGON_OFFSET_FILL);
    gl.polygonOffset(1.2, 1.6);
    use(passes.caster);
    drawBatches(batches);
    gl.disable(gl.POLYGON_OFFSET_FILL);

    gl.bindFramebuffer(gl.FRAMEBUFFER, scene.framebuffer);
    gl.viewport(0, 0, width, height);
    gl.clearBufferfv(gl.DEPTH, 0, [1]);
    bindTextures(shadow.depth, null);
    use(passes.surface);
    drawBatches(batches);
    use(passes.sky);
    drawScreen();

    gl.disable(gl.DEPTH_TEST);
    gl.bindFramebuffer(gl.FRAMEBUFFER, framebuffer);
    bindTextures(scene.color, scene.depth);
    use(passes.resolve);
    drawScreen();
    bindTextures(null, null);
    gl.bindVertexArray(null);
    gl.bindBuffer(gl.ARRAY_BUFFER, null);
  }

  /** Returns the last frame's depth from 0 to 1, with rows from bottom to top. */
  function readDepth() {
    const { width, height, depth } = scene;
    const bits = gl.createTexture();
    gl.bindTexture(gl.TEXTURE_2D, bits);
    gl.texStorage2D(gl.TEXTURE_2D, 1, gl.R32UI, width, height);
    const framebuffer = gl.createFramebuffer();
    gl.bindFramebuffer(gl.FRAMEBUFFER, framebuffer);
    gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, bits, 0);
    gl.viewport(0, 0, width, height);
    bindTextures(null, depth);
    gl.useProgram(passes.depth.program);
    drawScreen();
    const rgba = new Uint32Array(width * height * 4);
    gl.readPixels(0, 0, width, height, gl.RGBA_INTEGER, gl.UNSIGNED_INT, rgba);
    bindTextures(null, null);
    gl.bindVertexArray(null);
    gl.bindFramebuffer(gl.FRAMEBUFFER, null);
    gl.deleteFramebuffer(framebuffer);
    gl.deleteTexture(bits);
    return new Float32Array(rgba.filter((_, i) => i % 4 === 0).buffer);
  }

  return { draw, readDepth };
}

function program(gl, vertex, fragment, samplers = {}) {
  const id = gl.createProgram();
  const shaders = [[gl.VERTEX_SHADER, vertex], [gl.FRAGMENT_SHADER, fragment]].map(([type, text]) => {
    const shader = gl.createShader(type);
    gl.shaderSource(shader, text);
    gl.compileShader(shader);
    gl.attachShader(id, shader);
    return shader;
  });
  gl.linkProgram(id);
  if (!gl.getProgramParameter(id, gl.LINK_STATUS)) {
    const logs = [...shaders.map(shader => gl.getShaderInfoLog(shader)), gl.getProgramInfoLog(id)];
    throw new Error('Mesh shader failed: ' + logs.filter(Boolean).join('\n'));
  }
  for (const shader of shaders) gl.deleteShader(shader);
  gl.useProgram(id);
  for (const [name, unit] of Object.entries(samplers)) gl.uniform1i(gl.getUniformLocation(id, name), unit);
  return { program: id, frame: gl.getUniformLocation(id, 'frame[0]') };
}

// A depth-only target is sampled as a shadow map with hardware comparison.
function target(gl, width, height, withColor = false) {
  const framebuffer = gl.createFramebuffer();
  gl.bindFramebuffer(gl.FRAMEBUFFER, framebuffer);
  const attach = (format, attachment, filter) => {
    const texture = gl.createTexture();
    gl.bindTexture(gl.TEXTURE_2D, texture);
    gl.texStorage2D(gl.TEXTURE_2D, 1, format, width, height);
    for (const axis of [gl.TEXTURE_WRAP_S, gl.TEXTURE_WRAP_T]) gl.texParameteri(gl.TEXTURE_2D, axis, gl.CLAMP_TO_EDGE);
    for (const size of [gl.TEXTURE_MIN_FILTER, gl.TEXTURE_MAG_FILTER]) gl.texParameteri(gl.TEXTURE_2D, size, filter);
    gl.framebufferTexture2D(gl.FRAMEBUFFER, attachment, gl.TEXTURE_2D, texture, 0);
    return texture;
  };
  const depth = attach(gl.DEPTH_COMPONENT24, gl.DEPTH_ATTACHMENT, withColor ? gl.NEAREST : gl.LINEAR);
  let color = null;
  if (withColor) {
    color = attach(gl.RGBA8, gl.COLOR_ATTACHMENT0, gl.NEAREST);
  } else {
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_COMPARE_MODE, gl.COMPARE_REF_TO_TEXTURE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_COMPARE_FUNC, gl.LEQUAL);
    gl.drawBuffers([gl.NONE]);
    gl.readBuffer(gl.NONE);
  }
  const status = gl.checkFramebufferStatus(gl.FRAMEBUFFER);
  gl.bindTexture(gl.TEXTURE_2D, null);
  gl.bindFramebuffer(gl.FRAMEBUFFER, null);
  const dispose = () => {
    gl.deleteFramebuffer(framebuffer);
    gl.deleteTexture(depth);
    gl.deleteTexture(color);
  };
  if (status !== gl.FRAMEBUFFER_COMPLETE) {
    dispose();
    throw new Error('Mesh framebuffer is incomplete: 0x' + status.toString(16));
  }
  return { framebuffer, depth, color, width, height, dispose };
}

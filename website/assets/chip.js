// The same orthographic camera as render_stack.py. Separate the plates in
// camera space so tilting the package never pushes the labels out of reach.
const vertex = `#version 300 es
layout(location=0) in vec4 position;
layout(location=1) in vec4 normalMetal;
layout(location=2) in vec4 colorRoughness;
layout(location=3) in vec3 offset;
uniform vec3 pose;
out vec3 normal, local;
out vec4 surface;
out float metal, layer;

void main() {
  float yaw = .627 + pose.x * .52;
  float pitch = .535 + pose.y * .18;
  vec3 right = vec3(cos(yaw), sin(yaw), 0.);
  vec3 up = vec3(-sin(yaw) * sin(pitch), cos(yaw) * sin(pitch), cos(pitch));
  mat3 view = transpose(mat3(right, up, cross(right, up)));
  layer = position.w;
  local = position.xyz * .0001 + offset;
  normal = view * normalMetal.xyz;
  metal = normalMetal.w;
  surface = colorRoughness;

  float open = pose.z;
  vec3 p = local;
  // Seat each layer against its neighbour when fully assembled.
  p.z += (1. - open) * (layer < 0. ? -.305 : layer > 0. ? .38 : .035);
  p = view * p;
  vec2 screen = p.xy * mix(.131, .083 - max(pose.y, 0.) * .012, open);
  screen += vec2(-.08, .008) * smoothstep(0., .86, open);
  screen += layer * open * vec2(.071 * pose.x, .241);
  gl_Position = vec4(screen * vec2(2., 2.5), -(p.z + layer * open * 5.) * .1, 1.);
}`;

const fragment = `#version 300 es
precision highp float;
in vec3 normal, local;
in vec4 surface;
in float metal, layer;
uniform vec3 pose;
out vec4 pixel;

// Long softboxes reflected across the brushed lid, bevels and turned pins.
float strip(float d, float width) {
  float t = d / width;
  return 1. / (1. + t * t);
}
void main() {
  vec3 n = normalize(normal);
  vec3 r = reflect(vec3(0.,0.,-1.), n);
  float top = smoothstep(.55, .74, n.y);
  float rough = surface.w;
  vec3 base = surface.rgb;
  vec2 uv = local.xy;
  float light = .19 + .44 * max(dot(n, normalize(vec3(-.4,.8,.45))), 0.);
  float band = uv.x + uv.y * .31 + pose.x * 1.04 + pose.y * .6;
  float key = strip(band + 1.76, rough * 1.13);
  float fill = strip(band - 2.6, rough * 1.9);
  vec3 tint = mix(vec3(1.), base, metal * .82);
  vec3 spec = vec3(.96,1.,1.08) * strip(r.x + .77, rough * .6)
            + vec3(.84,.9,1.) * strip(r.x - .58, rough * .48)
            + vec3(1.,.40,.14) * strip(r.y + .37, .09);
  spec += .45 * strip(r.y - .52, .07);
  vec3 color = base * light + spec * tint * metal * (1. - top);
  vec3 sky = vec3(.83,.91,1.);
  color += sky * (.93 * key + .34 * fill) * top * metal;
  if (layer > .5) {
    // The enamel Z and laser markings retain their colour under the light.
    float rim = max(abs(uv.x), abs(uv.y));
    if (base.r > .92) {
      color = base * vec3(1.08,.92,1.38) * (.61 + .52 * top - .08 * band) + .11 * spec + .065 * key;
    } else if (metal < .4) {
      color = base * .94 + .18 * key;
    } else if (local.z > .109) {
      // A broad graduation and a narrower reflection on the titanium face.
      color += sky * top * (.24 * strip(band + 1.44, .96) - .114 - .048 * band);
      color += vec3(.14,.06,.025) * (1. - smoothstep(.1, .77, rim));
    } else {
      color *= mix(.16, .94, smoothstep(1.58, 1.9, rim));
    }
  } else if (layer < -.5) {
    float edge = max(abs(uv.x), abs(uv.y));
    float shade = mix(.14, 1., smoothstep(1.68, 2.15, edge));
    color *= mix(shade, 1., smoothstep(0., .55, pose.z));
    if (local.z > .26 && base.r > .95) color *= vec3(1.38, 1.03, .74);
    if (local.z < .03) {
      color = (base * (.32 + .4 * n.z) + spec * tint * .68) *
              (.26 + .74 * smoothstep(1.5, 1.95, edge)) * (1. - smoothstep(-.28, .06, local.z) * .8);
    }
  } else {
    // Thin-film colour shift across the patterned silicon.
    float phase = band * 2.6 + pose.y * 3.;
    color += top * (.5 + .5 * cos(phase + vec3(0., 2., 4.))) * .16;
    color *= vec3(1.14,1.1,1.15);
    color *= .44 + .56 * smoothstep(0., .42, pose.z);
  }
  vec3 peak = max(color - .8, 0.);
  pixel = vec4(min(color, .8) + peak / (1. + 5. * peak), 1.);
}`;

function pipeline(gl, mesh) {
  const program = gl.createProgram();
  for (const [type, source] of [[gl.VERTEX_SHADER, vertex], [gl.FRAGMENT_SHADER, fragment]]) {
    const shader = gl.createShader(type);
    gl.shaderSource(shader, source);
    gl.compileShader(shader);
    gl.attachShader(program, shader);
    gl.deleteShader(shader);
  }
  gl.linkProgram(program);
  if (!gl.getProgramParameter(program, gl.LINK_STATUS)) throw Error(gl.getProgramInfoLog(program));
  gl.useProgram(program);
  const pose = gl.getUniformLocation(program, 'pose');
  gl.enable(gl.DEPTH_TEST);
  gl.enable(gl.CULL_FACE);
  gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer());
  gl.bufferData(gl.ARRAY_BUFFER, mesh, gl.STATIC_DRAW);

  // Each batch contains two counts, packed 16-byte vertices and XYZ offsets.
  const batches = [];
  for (let start = 0; start < mesh.byteLength;) {
    const [count, copies] = new Uint32Array(mesh, start, 2);
    if (!count || !copies || start + 8 + count * 16 + copies * 12 > mesh.byteLength) {
      throw Error('Invalid chip geometry');
    }
    const vao = gl.createVertexArray();
    gl.bindVertexArray(vao);
    start += 8;
    gl.vertexAttribPointer(0, 4, gl.SHORT, false, 16, start);
    gl.vertexAttribPointer(1, 4, gl.BYTE, true, 16, start + 8);
    gl.vertexAttribPointer(2, 4, gl.UNSIGNED_BYTE, true, 16, start + 12);
    start += count * 16;
    gl.vertexAttribPointer(3, 3, gl.FLOAT, false, 12, start);
    gl.vertexAttribDivisor(3, 1);
    start += copies * 12;
    for (let i = 0; i < 4; i++) gl.enableVertexAttribArray(i);
    batches.push({vao, count, copies});
  }
  return (x, y, reveal) => {
    gl.viewport(0, 0, gl.drawingBufferWidth, gl.drawingBufferHeight);
    gl.clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT);
    gl.uniform3f(pose, x, y, reveal);
    for (const {vao, count, copies} of batches) {
      gl.bindVertexArray(vao);
      gl.drawArraysInstanced(gl.TRIANGLES, 0, count, copies);
    }
  };
}

export async function createChip(canvas, redraw) {
  const response = await fetch(canvas.dataset.mesh);
  if (!response.ok) throw Error('Could not load chip');
  const stream = response.body.pipeThrough(new DecompressionStream('gzip'));
  const mesh = await new Response(stream).arrayBuffer();
  const gl = canvas.getContext('webgl2', {antialias: true, alpha: true});
  if (!gl) return;
  let draw = pipeline(gl, mesh);
  let width, lastTime = 0, slowFrames = 0;
  canvas.addEventListener('webglcontextlost', event => {
    event.preventDefault();
    canvas.hidden = true;
    draw = null;
  });
  canvas.addEventListener('webglcontextrestored', () => {
    draw = pipeline(gl, mesh);
    redraw();
  });
  function resize() {
    width = canvas.parentElement.clientWidth;
    redraw();
  }
  new ResizeObserver(resize).observe(canvas.parentElement);
  window.addEventListener('resize', resize);
  resize();
  return (x, y, reveal, moving) => {
    if (!draw || !width) return;
    // Only relax supersampling after several slow frames in one gesture.
    // Keep MSAA and always resolve the final pose at the full pixel density.
    const now = performance.now();
    if (!moving) slowFrames = 0;
    else if (slowFrames < 4) slowFrames = now - lastTime > 25 ? slowFrames + 1 : 0;
    lastTime = now;
    const density = slowFrames >= 4 ? Math.min(devicePixelRatio, 1.5) : Math.max(devicePixelRatio, 2);
    const pixels = Math.min(1600, Math.round(width * density));
    if (canvas.width !== pixels) {
      canvas.width = pixels;
      canvas.height = Math.round(pixels * .8);
    }
    draw(x, y, reveal);
    canvas.hidden = false;
  };
}

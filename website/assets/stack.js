// Measure the fixed stage so moving the layers can't move the target itself.
const stage = document.querySelector('.stack');
const toggle = stage.querySelector('button');
const legend = stage.querySelector('.legend');
const canvas = stage.querySelector('canvas');
let drawChip;
const motion = matchMedia('(prefers-reduced-motion: no-preference)');
const touchScreen = matchMedia('(hover: none) and (pointer: coarse)');
let pointer, override, frame, lastTime;
let finger, hold, tilting = false;
let x = 0, y = 0, reveal = 0;
let goalX = 0, goalY = 0, goalReveal = 0;
let velocity = 0;
let visible = true;

function render() {
  if (visible) drawChip?.(x, y, reveal, frame != null);
  stage.style.setProperty('--x', x.toFixed(4));
  stage.style.setProperty('--y', y.toFixed(4));
  stage.style.setProperty('--reveal', reveal.toFixed(4));
  const expanded = reveal >= .64;
  if (expanded !== (toggle.getAttribute('aria-expanded') === 'true')) {
    toggle.setAttribute('aria-expanded', String(expanded));
    legend.setAttribute('aria-hidden', String(!expanded));
  }
}

function paint(time) {
  const elapsed = Math.max(0, Math.min(time - lastTime, 80));
  lastTime = time;
  const follow = 1 - Math.exp(-elapsed / (tilting ? 42 : 76));
  x += (goalX - x) * follow;
  y += (goalY - y) * follow;
  // Critically damped opening, preserving velocity when the pointer reverses.
  const dt = elapsed / 55;
  const distance = reveal - goalReveal;
  const step = (velocity + distance) * dt;
  reveal = goalReveal + (distance + step) * Math.exp(-dt);
  velocity = (velocity - step) * Math.exp(-dt);
  const delta = Math.abs(x - goalX) + Math.abs(y - goalY) + Math.abs(reveal - goalReveal) + Math.abs(velocity);
  if (delta < .001 || !visible) {
    x = goalX;
    y = goalY;
    reveal = goalReveal;
    velocity = 0;
    frame = null;
  } else {
    frame = requestAnimationFrame(paint);
  }
  render();
}

function aim(amount, dx = 0, dy = 0) {
  goalReveal = amount;
  // Amplify small movements near the center and limit tilt at the edges.
  goalX = Math.tanh(3 * dx) * amount;
  goalY = Math.tanh(2.4 * dy) * amount;
  if (!motion.matches) {
    cancelAnimationFrame(frame);
    frame = null;
    x = y = velocity = 0;
    reveal = amount;
    render();
  } else if (frame == null && (goalReveal !== reveal || goalX !== x || goalY !== y)) {
    lastTime = performance.now();
    frame = requestAnimationFrame(paint);
  }
}

function smooth(value) {
  const t = Math.max(0, Math.min(1, value));
  return t * t * (3 - 2 * t);
}

function track() {
  if (!visible || !motion.matches || tilting || (!pointer && !touchScreen.matches)) return;
  const bounds = stage.getBoundingClientRect();
  if (!pointer) {
    // Use the distance from the page top to alignment as the travel range.
    // A chip already visible on load stays closed until the page scrolls.
    const offset = bounds.top + bounds.height / 2 - innerHeight / 2;
    const range = Math.min(innerHeight / 2, scrollY + offset);
    const progress = range > 0 ? smooth(1 - Math.abs(offset) / range) : 0;
    aim(override ?? progress);
    return;
  }

  const dx = (pointer.x - bounds.left) / bounds.width - .5;
  const dy = (pointer.y - bounds.top) / bounds.height - .5;
  // A vertical strip keeps all three layers in reach once they separate.
  const distance = Math.hypot(dx, Math.max(0, Math.abs(dy) - .18) * 1.3);
  // Start lifting over the introductory text. Keep the fully open area fixed.
  const outer = 1.52, inner = .26;
  if (distance >= outer) override = undefined;
  aim(override ?? smooth((outer - distance) / (outer - inner)), dx, dy);
}

function tilt(touch) {
  const bounds = stage.getBoundingClientRect();
  tilting = true;
  override = undefined;
  aim(1, (touch.clientX - bounds.left) / bounds.width - .5,
      (touch.clientY - bounds.top) / bounds.height - .5);
}

function release(event) {
  clearTimeout(hold);
  finger = null;
  if (!tilting) return;
  // A long press must not also dispatch a tap on the disclosure button.
  if (event.type === 'touchend' && event.cancelable) event.preventDefault();
  tilting = false;
  aim(1);
  track();
}

// Let quick vertical swipes scroll. A hold or a deliberate horizontal drag
// takes control of the tilt until release. Multi-touch stays with the browser.
stage.addEventListener('touchstart', event => {
  if (!motion.matches || event.touches.length !== 1) return release(event);
  if (event.target.closest('.stack-action')) return;
  pointer = undefined;
  finger = event.touches[0];
  hold = setTimeout(() => tilt(finger), 160);
}, { passive: true });
stage.addEventListener('touchmove', event => {
  if (!finger) return;
  if (!event.cancelable || event.touches.length !== 1) return release(event);
  const touch = event.touches[0];
  if (!tilting) {
    const dx = Math.abs(touch.clientX - finger.clientX);
    const dy = Math.abs(touch.clientY - finger.clientY);
    if (dy >= dx) return release(event);
  }
  clearTimeout(hold);
  event.preventDefault();
  tilt(touch);
}, { passive: false });
stage.addEventListener('touchend', release, { passive: false });
stage.addEventListener('touchcancel', release);

function reset(event) {
  if (event.pointerType === 'touch') return;
  clearTimeout(hold);
  tilting = false;
  finger = pointer = override = undefined;
  aim(0);
  if (event.type === 'change') track();
}

toggle.disabled = false;
new IntersectionObserver(([entry]) => {
  visible = entry.isIntersecting;
  if (visible) {
    track();
    render();
  }
}, {rootMargin: '60px'}).observe(stage);
window.addEventListener('pointermove', event => {
  if (!motion.matches || touchScreen.matches || event.pointerType === 'touch') return;
  pointer = { x: event.clientX, y: event.clientY };
  track();
});
window.addEventListener('scroll', () => {
  if (touchScreen.matches && motion.matches) override = undefined;
  track();
}, { passive: true });
window.addEventListener('resize', track);
window.addEventListener('focus', track);
document.documentElement.addEventListener('pointerleave', reset);
window.addEventListener('pointercancel', reset);
window.addEventListener('blur', reset);
motion.addEventListener('change', reset);
touchScreen.addEventListener('change', reset);
track();

// Touch and keyboard can always toggle the view. An explicit choice also
// lasts until the next touch scroll or the mouse leaves the approach area.
toggle.addEventListener('click', () => {
  override = (override ?? reveal) >= .64 ? 0 : 1;
  aim(override);
});
window.addEventListener('keydown', event => {
  if (event.key === 'Escape' && goalReveal) {
    override = 0;
    aim(0);
  }
});

// Keep the interactive image stack until a full WebGL frame is ready.
if (window.WebGL2RenderingContext && window.DecompressionStream) {
  const renderer = new URL(canvas.dataset.renderer, document.baseURI);
  import(renderer.href).then(async ({createChip}) => {
    drawChip = await createChip(canvas, render);
    render();
  }).catch(error => console.warn('Using the image stack.', error));
}

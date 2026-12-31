const steps = Array.from(document.querySelectorAll('.steps a'));
const shot = document.querySelector('#shot');
const zoom = document.querySelector('#zoom');
const dark = zoom.querySelector('source');
const preference = matchMedia(dark.media);
const images = steps.map(link => ({light: link.href, dark: link.dataset.dark}));
const caption = document.querySelector('#caption');
const modal = document.querySelector('dialog');
let current = 0;

// The picture element chooses the inline image. Keep full-size links and
// an open viewer in sync when the OS switches appearance mid-tour.
function syncLinks() {
  steps.forEach((link, i) => {
    link.href = preference.matches ? images[i].dark : images[i].light;
  });
  zoom.href = steps[current].href;
  if (modal.open) modal.querySelector('img').src = zoom.href;
}

function showStep(index) {
  current = (index + steps.length) % steps.length;
  const step = steps[current];
  steps.forEach((link, i) => {
    if (i === current) link.setAttribute('aria-current', 'step');
    else link.removeAttribute('aria-current');
  });
  dark.srcset = images[current].dark;
  shot.src = images[current].light;
  zoom.href = step.href;
  shot.alt = step.dataset.alt;
  caption.textContent = step.querySelector('span').textContent;
}

steps.forEach((step, index) => {
  step.addEventListener('click', event => {
    if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    event.preventDefault();
    showStep(index);
    // WebKit can leave keyboard focus on the previous control after a pointer click.
    step.focus({ preventScroll: true });
  });
  step.addEventListener('keydown', event => {
    const move = {ArrowUp: -1, ArrowLeft: -1, ArrowRight: 1, ArrowDown: 1}[event.key];
    if (!move) return;
    event.preventDefault();
    showStep(index + move);
    steps[current].focus();
  });
});
caption.hidden = false;
preference.addEventListener('change', syncLinks);
syncLinks();
showStep(0);

zoom.addEventListener('click', event => {
  if (!modal.showModal || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
  event.preventDefault();
  const image = modal.querySelector('img');
  image.src = zoom.href;
  image.alt = shot.alt;
  zoom.focus({ preventScroll: true });
  modal.showModal();
});
modal.onclick = () => modal.close();

const copy = document.querySelector('.copy');
const command = document.querySelector('.terminal code');
copy.hidden = false;
copy.setAttribute('aria-live', 'polite');
let reset;
copy.onclick = async () => {
  clearTimeout(reset);
  try {
    await navigator.clipboard.writeText(command.textContent);
    copy.textContent = 'Copied';
  } catch {
    const selection = window.getSelection();
    selection.selectAllChildren(command);
    copy.textContent = 'Select & copy';
  }
  reset = setTimeout(() => { copy.textContent = 'Copy'; }, 2400);
};

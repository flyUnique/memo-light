import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import test from 'node:test';

function luminance(hex) {
  const [red, green, blue] = [1, 3, 5].map(index => {
    const channel = Number.parseInt(hex.slice(index, index + 2), 16) / 255;
    return channel <= 0.04045 ? channel / 12.92 : ((channel + 0.055) / 1.055) ** 2.4;
  });
  return 0.2126 * red + 0.7152 * green + 0.0722 * blue;
}

function contrast(foreground, background) {
  const first = luminance(foreground);
  const second = luminance(background);
  return (Math.max(first, second) + 0.05) / (Math.min(first, second) + 0.05);
}

for (const appearance of ['base', 'dark']) {
  test(`${appearance} workbench actions have readable labels and visible focus`, async () => {
    const path = `../entry/src/main/resources/${appearance}/element/color.json`;
    const { color } = JSON.parse(await readFile(new URL(path, import.meta.url), 'utf8'));
    const palette = Object.fromEntries(color.map(({ name, value }) => [name, value]));
    const secondary = palette.secondary_action_text;
    assert.match(secondary, /^#[0-9A-Fa-f]{6}$/);
    assert.ok(contrast(palette.accent_text, palette.accent) >= 4.5, 'primary label');
    assert.ok(contrast(secondary, palette.canvas) >= 4.5, 'secondary label');
    assert.ok(contrast(secondary, palette.panel) >= 4.5, 'focus, checkbox and progress against card');
    assert.ok(contrast(palette.warning, palette.panel) >= 4.5, 'inline field errors');
    assert.ok(contrast(palette.muted, palette.panel) >= 3, 'unchecked checkbox');
  });
}

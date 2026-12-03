const WIDE_BREAKPOINT = 840;
export const SIDE_NAVIGATION_WIDTH = 160;

export function usesWideLayout(width: number, height: number): boolean {
  return Number.isFinite(width) && Number.isFinite(height) && height > 0 &&
    width >= WIDE_BREAKPOINT && width > height;
}

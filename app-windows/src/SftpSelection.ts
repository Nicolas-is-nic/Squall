export type Selection = { paths: Set<string>; start?: string };

export function selectAll(order: string[] = []): Selection {
  return { paths: new Set(order), start: order[0] };
}

export function retain(selection: Selection, order: string[]): Selection {
  const paths = new Set(order.filter((path) => selection.paths.has(path)));
  if (paths.size === selection.paths.size) return selection;
  const start = selection.start && paths.has(selection.start) ? selection.start : undefined;
  return { paths, start };
}

export function pick(selection: Selection, order: string[], path: string, toggle = false, range = false): Selection {
  const { start } = selection;
  const paths = new Set(toggle ? selection.paths : []);
  if (range && start && order.includes(start)) {
    const a = order.indexOf(start);
    const b = order.indexOf(path);
    for (const key of order.slice(Math.min(a, b), Math.max(a, b) + 1)) paths.add(key);
    return { start, paths };
  }
  if (range) return selectAll([path]);
  if (paths.delete(path)) return { paths, start: start === path ? order.find((key) => paths.has(key)) : start };
  paths.add(path);
  return { paths, start: path };
}

const KIB = 1024;

export function formatBytes(bytes: number): string {
  if (bytes < KIB) {
    return `${Math.max(bytes, 0)} B`;
  }
  const units = [
    { label: "TB", bytes: KIB ** 4 },
    { label: "GB", bytes: KIB ** 3 },
    { label: "MB", bytes: KIB ** 2 },
    { label: "KB", bytes: KIB },
  ];
  for (const unit of units) {
    if (bytes >= unit.bytes) {
      const value = bytes / unit.bytes;
      // One decimal below ten and none above: the leading digits are what a
      // person reads, and 412.7 GB is no more useful than 412 GB.
      return `${value < 10 ? value.toFixed(1) : value.toFixed(0)} ${unit.label}`;
    }
  }
  return `${bytes} B`;
}

// Replaces every "/Users/<name>" with "~", so paths and reports shown or
// copied from the launcher don't carry the account name.
export function withHomeShortened(text: string): string {
   return text.replace(/\/Users\/[^/\s]+/g, "~");
}

export function gigabytes(bytes: number): string {
   return `${Math.round(bytes / 1024 ** 3)} GB`;
}

// Enough of a hash to tell builds apart at a glance; reports carry the whole value.
export function shortHash(hash: string): string {
   const shownLength = 16;
   return hash.length > shownLength ? `${hash.slice(0, shownLength)}...` : hash;
}

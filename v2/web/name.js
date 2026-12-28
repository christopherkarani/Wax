/** What the folder of a store is called. A name may have characters that no file can have. */
export function called(name) {
  if (typeof name !== "string" || name === "") throw new TypeError("a store needs a name");
  let folder;
  try {
    folder = encodeURIComponent(name).replaceAll(".", "%2E");
  } catch {
    throw new TypeError("the name of a store has half of a character in it");
  }
  // No file on a disk may have a longer one.
  if (folder.length > 255) throw new TypeError("the name of the store is too long");
  return folder;
}

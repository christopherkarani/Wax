/** What the folder of a store is called. A name may have characters that no file can have. */
export function called(name) {
  return encodeURIComponent(name).replaceAll(".", "%2E");
}

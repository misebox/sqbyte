/** Saves a blob as a file. A blob: URL works under the page's CSP and keeps the token out of the URL. */
export function saveBlob(blob: Blob, fileName: string) {
  const url = URL.createObjectURL(blob);
  const link = document.createElement("a");
  link.href = url;
  link.download = fileName;
  link.click();
  setTimeout(() => URL.revokeObjectURL(url));
}

/** name with the characters that file systems refuse changed to "_". */
export function safeFileName(name: string): string {
  return name.replace(/[\\/:*?"<>|\u0000-\u001f]/g, "_").trim() || "export";
}

export function fileNameOf(name: string, extension: string): string {
  return `${safeFileName(name)}.${extension}`;
}

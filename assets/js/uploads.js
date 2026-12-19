// S3 checks the staged bytes against this digest when the policy asks for one;
// the control plane HEADs it back.
const sha256 = async file => {
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", await file.arrayBuffer()))
  return btoa(String.fromCharCode(...digest))
}

export const uploaders = {
  ClayS3(entries, onViewError) {
    entries.forEach(async entry => {
      const xhr = new XMLHttpRequest()
      const form = new FormData()
      Object.entries(entry.meta.fields).forEach(([key, value]) => form.append(key, value))
      if (entry.meta.fields["x-amz-checksum-algorithm"]) {
        try {
          form.append("x-amz-checksum-sha256", await sha256(entry.file))
        } catch (_error) {
          return entry.error()
        }
      }
      form.append("file", entry.file)
      onViewError(() => xhr.abort())
      xhr.upload.addEventListener("progress", event => {
        if (event.lengthComputable) entry.progress(Math.min(99, event.loaded / event.total * 100))
      })
      xhr.addEventListener("load", () => {
        if (xhr.status === 204) entry.progress(100)
        else entry.error()
      })
      xhr.addEventListener("error", () => entry.error())
      xhr.addEventListener("timeout", () => entry.error())
      xhr.addEventListener("abort", () => entry.error())
      xhr.open("POST", entry.meta.url)
      xhr.timeout = 120000
      xhr.send(form)
    })
  },
}

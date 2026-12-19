import {handle} from "./openscad_runner.js"

// The Sketch page's renderer, off the main thread (openscad_runner.js).
self.onmessage = ({data}) => handle(data, (reply, transfer) => self.postMessage(reply, transfer))

const { contextBridge, ipcRenderer } = require('electron');

contextBridge.exposeInMainWorld('recorder', {
  onStart: (callback) => ipcRenderer.on('start-recording', () => callback()),
  onStop: (callback) => ipcRenderer.on('stop-recording', () => callback()),
  sendAudio: (wavBytes) => ipcRenderer.send('audio-data', wavBytes),
  sendError: (message) => ipcRenderer.send('audio-error', message),
});

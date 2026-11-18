const { app, BrowserWindow, Tray, Menu, globalShortcut, clipboard, Notification, nativeImage, ipcMain } = require('electron');
const fs = require('fs');
const path = require('path');
const os = require('os');
const { spawn } = require('child_process');

// Global state
let tray = null;
let recorderWindow = null;
let isRecording = false;
let audioFilePath = null;

// Helper function: Create a simple colored circle icon
function createColoredIcon(color) {
  const size = 16;
  const canvas = `
    <svg width="${size}" height="${size}" xmlns="http://www.w3.org/2000/svg">
      <circle cx="${size/2}" cy="${size/2}" r="${size/2 - 2}" fill="${color}" stroke="white" stroke-width="1"/>
    </svg>
  `;
  const icon = nativeImage.createFromDataURL(`data:image/svg+xml;base64,${Buffer.from(canvas).toString('base64')}`);
  icon.setTemplateImage(false);
  return icon;
}

// Prevent app from quitting when all windows are closed (menu bar app behavior)
app.dock.hide();

// App initialization
app.whenReady().then(() => {
  createTray();
  registerGlobalShortcut();

  console.log('Voice to Text app started successfully!');
  console.log('Press Cmd+Shift+V to start/stop recording');
});

// Create menu bar tray icon
function createTray() {
  // Create an empty/transparent icon - we'll use text only
  const emptyIcon = nativeImage.createEmpty();
  tray = new Tray(emptyIcon);
  tray.setTitle('●'); // Small dot when idle

  const contextMenu = Menu.buildFromTemplate([
    {
      label: 'Record Voice (Cmd+Shift+V)',
      click: () => toggleRecording()
    },
    { type: 'separator' },
    {
      label: 'About',
      click: () => {
        new Notification({
          title: 'Voice to Text',
          body: 'Simple voice-to-text app\nPress Cmd+Shift+V to record'
        }).show();
      }
    },
    { type: 'separator' },
    { label: 'Quit', role: 'quit' }
  ]);

  tray.setContextMenu(contextMenu);
  tray.setToolTip('Voice to Text - Press Cmd+Shift+V');
}

// Register global keyboard shortcut
function registerGlobalShortcut() {
  const success = globalShortcut.register('CommandOrControl+Shift+V', () => {
    toggleRecording();
  });

  if (!success) {
    console.error('Global shortcut registration failed!');
    console.error('Cmd+Shift+V might already be in use by another app');

    new Notification({
      title: 'Hotkey Registration Failed',
      body: 'Could not register Cmd+Shift+V. Use menu bar to record instead.'
    }).show();
  } else {
    console.log('Global shortcut registered: Cmd+Shift+V');
  }
}

// Toggle recording on/off
function toggleRecording() {
  if (!isRecording) {
    startRecording();
  } else {
    stopRecording();
  }
}

// Start audio recording using sox directly (produces proper WAV)
function startRecording() {
  isRecording = true;

  // Generate unique filename for this recording
  const timestamp = Date.now();
  audioFilePath = path.join(os.tmpdir(), `voice-${timestamp}.wav`);

  console.log('Starting recording...');
  console.log('Saving to:', audioFilePath);

  // Update tray to show recording state
  updateTrayState('recording');

  // Show notification
  new Notification({
    title: 'Recording...',
    body: 'Speak now. Press Cmd+Shift+V again to stop.',
    silent: true
  }).show();

  // Use sox directly — records proper WAV with headers
  soxProcess = spawn('sox', [
    '-d',              // default audio input device
    '-r', '16000',     // 16kHz sample rate
    '-c', '1',         // mono
    '-b', '16',        // 16-bit
    audioFilePath      // output file
  ]);

  soxProcess.stderr.on('data', (data) => {
    console.log('sox:', data.toString().trim());
  });

  soxProcess.on('error', (err) => {
    console.error('sox failed to start:', err);
    isRecording = false;
    updateTrayState('normal');
  });
}

// Stop audio recording
function stopRecording() {
  if (!soxProcess) {
    console.error('No active recording to stop');
    return;
  }

  isRecording = false;

  console.log('Stopping recording...');

  // Update tray to show processing state
  updateTrayState('processing');

  // Capture the file path before it could change
  const currentFilePath = audioFilePath;

  // Send SIGINT to sox so it finalizes the WAV file properly
  const proc = soxProcess;
  soxProcess = null;

  proc.on('close', (code, signal) => {
    console.log('Sox process closed, code:', code, 'signal:', signal, 'file:', currentFilePath);
    try {
      if (fs.existsSync(currentFilePath)) {
        const size = fs.statSync(currentFilePath).size;
        console.log('WAV file size:', size, 'bytes');
        // Copy to a debug location so we can inspect
        const debugPath = path.join(os.homedir(), 'voice-to-text-debug.wav');
        fs.copyFileSync(currentFilePath, debugPath);
        console.log('Debug copy saved to:', debugPath);
        if (size > 44) {
          transcribeAudio(currentFilePath);
        } else {
          handleTranscriptionError('Recording produced no audio data');
        }
      } else {
        handleTranscriptionError('Audio file not found after recording');
      }
    } catch (err) {
      console.error('Error preparing audio:', err);
      handleTranscriptionError('Failed to process audio file');
    }
  });

  proc.kill('SIGTERM');
}

// Transcribe audio using speech recognition
function transcribeAudio(filePath) {
  console.log('Transcribing audio...');

  // Check if audio file exists
  if (!fs.existsSync(filePath)) {
    handleTranscriptionError('Audio file not found');
    return;
  }

  // Use Python with SpeechRecognition library for transcription
  // This requires: pip3 install SpeechRecognition
  const pythonScript = `
import speech_recognition as sr
import sys

try:
    file_path = sys.argv[1]
    recognizer = sr.Recognizer()
    with sr.AudioFile(file_path) as source:
        audio_data = recognizer.record(source)
        text = recognizer.recognize_google(audio_data)
        print(text)
        sys.exit(0)
except sr.UnknownValueError:
    print("ERROR:Could not understand audio")
    sys.exit(1)
except sr.RequestError as e:
    print(f"ERROR:API error: {e}")
    sys.exit(2)
except Exception as e:
    print(f"ERROR:{e}")
    sys.exit(3)
  `;

  const pythonPath = path.join(__dirname, '.venv', 'bin', 'python3');
  const python = spawn(pythonPath, ['-c', pythonScript, filePath]);

  let output = '';
  let errorOutput = '';

  python.stdout.on('data', (data) => {
    output += data.toString();
  });

  python.stderr.on('data', (data) => {
    errorOutput += data.toString();
  });

  python.on('close', (code) => {
    cleanup(filePath);

    if (code === 0 && output.trim()) {
      const transcription = output.trim();
      console.log('Transcription:', transcription);
      copyToClipboard(transcription);
    } else {
      const errorMessage = output.includes('ERROR:')
        ? output.split('ERROR:')[1].trim()
        : 'Transcription failed';
      handleTranscriptionError(errorMessage, errorOutput);
    }
  });
}

// Copy text to clipboard
function copyToClipboard(text) {
  clipboard.writeText(text);

  console.log('Copied to clipboard!');

  // Update tray to normal state
  updateTrayState('normal');

  // Show success notification
  new Notification({
    title: 'Transcribed!',
    body: `"${text}"\n\nReady to paste (Cmd+V)`,
    silent: false
  }).show();
}

// Handle transcription errors
function handleTranscriptionError(message, details = '') {
  console.error('Transcription error:', message);
  if (details) {
    console.error('Details:', details);
  }

  // Update tray to normal state
  updateTrayState('normal');

  let userMessage = message;

  // Provide helpful error messages
  if (message.includes('Could not understand audio')) {
    userMessage = 'No speech detected. Try speaking louder or reducing background noise.';
  } else if (message.includes('API error') || message.includes('network')) {
    userMessage = 'Internet connection required for transcription. Please check your connection.';
  } else if (message.includes('ModuleNotFoundError') || message.includes('speech_recognition')) {
    userMessage = 'Speech recognition not installed.\n\nRun: pip3 install SpeechRecognition';
  }

  // Show error notification
  new Notification({
    title: 'Transcription Failed',
    body: userMessage
  }).show();
}

// Update tray icon state
function updateTrayState(state) {
  let tooltip;
  let title;

  switch(state) {
    case 'recording':
      // Show RED text for recording
      title = '🔴 REC';
      tooltip = 'RECORDING - Press Cmd+Shift+V to stop';
      break;

    case 'processing':
      // Show processing indicator
      title = '⏳ ...';
      tooltip = 'Processing transcription...';
      break;

    case 'normal':
    default:
      // Show small dot when idle
      title = '●';
      tooltip = 'Voice to Text - Press Cmd+Shift+V to record';
      break;
  }

  tray.setTitle(title);
  tray.setToolTip(tooltip);
}

// Cleanup temp audio file
function cleanup(filePath) {
  try {
    if (fs.existsSync(filePath)) {
      fs.unlinkSync(filePath);
      console.log('Cleaned up temp file:', filePath);
    }
  } catch (error) {
    console.error('Error cleaning up file:', error);
  }
}

// Cleanup on app quit
app.on('will-quit', () => {
  // Unregister all shortcuts
  globalShortcut.unregisterAll();

  // Stop any active recording
  if (soxProcess) {
    soxProcess.kill('SIGINT');
  }

  // Cleanup any temp files
  if (audioFilePath && fs.existsSync(audioFilePath)) {
    cleanup(audioFilePath);
  }
});

// Handle errors
process.on('uncaughtException', (error) => {
  console.error('Uncaught exception:', error);
});

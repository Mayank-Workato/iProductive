# Voice to Text - macOS App

Simple voice-to-text macOS menu bar app. Press a global hotkey to record your voice, and the transcribed text is automatically copied to your clipboard.

## Features

- 🎤 Global keyboard shortcut (Cmd+Shift+V)
- 📋 Automatic clipboard copy
- 🔔 Native macOS notifications
- 🎯 Menu bar app (unobtrusive)
- 🌐 Uses Google Speech Recognition API (requires internet)
- 🔒 Privacy-focused (audio deleted after transcription)

## Prerequisites

### 1. Install Node.js

```bash
node --version  # Should be v18 or higher
```

If not installed, download from [nodejs.org](https://nodejs.org/)

### 2. Install Xcode Command Line Tools

```bash
xcode-select --install
```

### 3. Install SoX (audio recording tool)

```bash
brew install sox
```

### 4. Install Python Speech Recognition

```bash
pip3 install SpeechRecognition
```

## Installation

1. Clone or navigate to this directory:
```bash
cd /Users/mayankchokhani/voice-to-text-mac
```

2. Dependencies are already installed (electron, node-record-lpcm16)

## Usage

### Start the App

```bash
npm start
```

The app will appear as a microphone icon in your menu bar.

### Record Voice

1. **Press Cmd+Shift+V** anywhere on your Mac
2. Speak your message
3. **Press Cmd+Shift+V again** to stop recording
4. Wait 2-5 seconds for transcription
5. Text is automatically copied to clipboard
6. **Press Cmd+V** to paste anywhere

### Alternative: Use Menu Bar

- Click the microphone icon in menu bar
- Select "Record Voice (Cmd+Shift+V)"

## Troubleshooting

### "Global shortcut registration failed"

- Another app is using Cmd+Shift+V
- Use the menu bar option instead
- Or quit other apps that might use this shortcut

### "Speech recognition not installed"

```bash
pip3 install SpeechRecognition
```

### "sox: command not found"

```bash
brew install sox
```

### "Could not understand audio"

- Speak louder and clearer
- Reduce background noise
- Try recording again
- Make sure your microphone is working (test in QuickTime)

### "Internet connection required"

- Google Speech Recognition requires internet
- Check your network connection
- The app uses Google's free speech-to-text API

### Microphone Permission Denied

1. Go to System Preferences > Privacy & Security
2. Select Microphone
3. Grant permission to the app

## How It Works

1. **Recording**: Uses SoX to capture audio at 16kHz mono (optimized for speech)
2. **Transcription**: Uses Google Speech Recognition API (free, requires internet)
3. **Clipboard**: Electron's clipboard module copies text automatically
4. **Cleanup**: Temp audio files are deleted after transcription

## Files

- `main.js` - Main application logic (~250 lines)
- `package.json` - Dependencies and configuration
- `README.md` - This file

## Privacy

- Audio is recorded to `/var/folders/*/T/voice-*.wav` temporarily
- Audio is sent to Google Speech Recognition API for transcription
- Audio file is automatically deleted after transcription
- No audio is stored permanently on your device
- No history or logs are kept

## Future Enhancements

- Offline speech recognition (no internet required)
- Customizable hotkey
- History of last 10 transcriptions
- Multi-language support
- Better error handling
- Custom menu bar icons

## License

ISC

## System Requirements

- macOS 10.15 (Catalina) or later
- Node.js 18+
- Internet connection (for transcription)
- Microphone access

#!/usr/bin/env python3
"""
Simple Voice-to-Text Client for macOS Catalina
Uses system audio recording instead of PyAudio
"""

import subprocess
import requests
import tempfile
import os
import time
import sqlite3
import datetime
from typing import Optional, List, Tuple

DEFAULT_SERVER_URL = os.environ.get("VOICE_SERVER_URL", "http://100.81.151.98:8000")

class SimpleVoiceClient:
    def __init__(self, server_url: str = DEFAULT_SERVER_URL, db_path: str = "transcriptions.db"):
        self.server_url = server_url.rstrip('/')
        self.db_path = db_path
        self.init_database()
    
    def init_database(self):
        """Initialize SQLite database for storing transcriptions"""
        db = sqlite3.connect(self.db_path)
        cursor = db.cursor()
        cursor.execute('''
            CREATE TABLE IF NOT EXISTS transcriptions (
                id INTEGER PRIMARY KEY,
                timestamp DATETIME DEFAULT CURRENT_TIMESTAMP,
                text TEXT NOT NULL,
                language TEXT,
                duration INTEGER,
                source TEXT DEFAULT 'recording'
            )
        ''')
        db.commit()
        db.close()
    
    def save_transcription(self, text: str, language: str = "unknown", duration: int = None, source: str = "recording"):
        """Save transcription to database"""
        db = sqlite3.connect(self.db_path)
        cursor = db.cursor()
        cursor.execute('''
            INSERT INTO transcriptions (text, language, duration, source)
            VALUES (?, ?, ?, ?)
        ''', (text, language, duration, source))
        db.commit()
        db.close()
    
    def get_transcriptions(self, limit: int = 20) -> List[Tuple]:
        """Get recent transcriptions from database"""
        db = sqlite3.connect(self.db_path)
        cursor = db.cursor()
        results = list(cursor.execute('''
            SELECT id, timestamp, text, language, duration, source
            FROM transcriptions
            ORDER BY timestamp DESC
            LIMIT ?
        ''', (limit,)))
        db.close()
        return results
        
    def test_server_connection(self) -> bool:
        """Test connection to the server"""
        try:
            response = requests.get(f"{self.server_url}/", timeout=5)
            if response.status_code == 200:
                data = response.json()
                print(f"✅ Server connected: {data}")
                return True
            else:
                print(f"❌ Server returned status {response.status_code}")
                return False
        except requests.exceptions.RequestException as e:
            print(f"❌ Cannot connect to server: {e}")
            return False
    
    def record_audio_system(self, duration: int = 5) -> str:
        """Record microphone audio with FFmpeg's macOS AVFoundation input."""
        temp_file = tempfile.NamedTemporaryFile(delete=False, suffix=".wav")
        temp_file.close()
        cmd = [
            "ffmpeg", "-hide_banner", "-loglevel", "error",
            "-f", "avfoundation", "-i", ":0",
            "-ar", "16000", "-ac", "1", "-t", str(duration),
            "-y", temp_file.name,
        ]

        print(f"🎤 Recording for {duration} seconds...")
        try:
            subprocess.run(cmd, check=True, capture_output=True, text=True)
            if os.path.getsize(temp_file.name) <= 44:
                raise RuntimeError("FFmpeg produced an empty audio recording")
        except FileNotFoundError as exc:
            os.unlink(temp_file.name)
            raise RuntimeError("FFmpeg is not installed or is not on PATH") from exc
        except subprocess.CalledProcessError as exc:
            os.unlink(temp_file.name)
            detail = (exc.stderr or "").strip()
            raise RuntimeError(
                "FFmpeg could not record from the microphone. Check AVFoundation "
                "support, device :0, and macOS microphone permission. " + detail
            ) from exc
        except Exception:
            if os.path.exists(temp_file.name):
                os.unlink(temp_file.name)
            raise

        print("✅ Recording completed")
        return temp_file.name
    
    def record_from_file(self, file_path: str) -> str:
        """Use an existing audio file for testing"""
        if not os.path.exists(file_path):
            print(f"❌ File not found: {file_path}")
            return None
        return file_path
    
    def transcribe_file(self, audio_file_path: str) -> Optional[Tuple[str, str]]:
        """Send audio file to server for transcription"""
        try:
            print("📤 Sending audio to server...")
            
            with open(audio_file_path, 'rb') as audio_file:
                files = {'audio': ('audio.wav', audio_file, 'audio/wav')}
                response = requests.post(
                    f"{self.server_url}/transcribe",
                    files=files,
                    timeout=120
                )
            
            if response.status_code == 200:
                result = response.json()
                text = result.get('text', '').strip()
                language = result.get('language', 'unknown')
                print(f"🌍 Detected language: {language}")
                return text, language
            else:
                print(f"❌ Transcription failed: {response.status_code} - {response.text}")
                return None
                
        except requests.exceptions.RequestException as e:
            print(f"❌ Network error: {e}")
            return None
    
    def interactive_mode(self):
        """Interactive mode with simplified recording"""
        print("🎙️  Simple Voice-to-Text Client (macOS Catalina)")
        print("Commands:")
        print("  'r' = record audio")
        print("  'f' = transcribe file") 
        print("  'h' = view transcription history")
        print("  't' = test server")
        print("  'q' = quit")
        
        while True:
            command = input("\n> ").strip().lower()
            
            if command == 'q':
                break
            elif command == 't':
                self.test_server_connection()
            elif command == 'r':
                duration = input("Recording duration (seconds, default 5): ").strip()
                try:
                    duration = int(duration) if duration else 5
                except ValueError:
                    duration = 5
                
                try:
                    audio_file = self.record_audio_system(duration)
                    result = self.transcribe_file(audio_file)
                    if result:
                        text, language = result
                        print(f"📝 Transcription: '{text}'")
                        self.save_transcription(text, language, duration, "recording")
                        print("💾 Saved to database")
                    else:
                        print("❌ Transcription failed")
                    
                    # Clean up
                    if os.path.exists(audio_file):
                        os.unlink(audio_file)
                except Exception as e:
                    print(f"❌ Recording failed: {e}")
                    
            elif command == 'f':
                file_path = input("Enter audio file path: ").strip()
                result = self.transcribe_file(file_path)
                if result:
                    text, language = result
                    print(f"📝 Transcription: '{text}'")
                    self.save_transcription(text, language, None, f"file:{os.path.basename(file_path)}")
                    print("💾 Saved to database")
                else:
                    print("❌ Transcription failed")
            elif command == 'h':
                print("\n📚 Recent Transcriptions:")
                transcriptions = self.get_transcriptions()
                if not transcriptions:
                    print("No transcriptions found.")
                else:
                    for i, (id, timestamp, text, language, duration, source) in enumerate(transcriptions[:10]):
                        print(f"{i+1}. [{timestamp}] ({language}) {source}: {text[:50]}{'...' if len(text) > 50 else ''}")
            else:
                print("Unknown command. Use 'r', 'f', 'h', 't', or 'q'")

def main():
    print("Simple Voice-to-Text Client for macOS 10.15.8")
    print("This version works without PyAudio compilation issues")
    
    server_url = input(f"Server URL (default: {DEFAULT_SERVER_URL}): ").strip()
    if not server_url:
        server_url = DEFAULT_SERVER_URL
    
    client = SimpleVoiceClient(server_url)
    
    # Test server first
    if not client.test_server_connection():
        print("Cannot connect to server. Make sure:")
        print("1. Confirm the server is reachable over Tailscale")
        print("2. Start server.py from this project's server environment")
        return
    
    client.interactive_mode()
    print("👋 Goodbye!")

if __name__ == "__main__":
    main()
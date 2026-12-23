import { describe, expect, test } from "bun:test";
import { audioMime, pickKeep } from "./keep";
import type { SourceProbe } from "./probe";

const MP4 = "mov,mp4,m4a,3gp,3g2,mj2";

function source(codec: string, container: string, bitrateKbps: number | null): SourceProbe {
  return { codec, container, bitrateKbps, durationSec: 180, sampleRate: 48000, hasVideo: false };
}

describe("pickKeep", () => {
  test("lossless всегда идёт в Opus", () => {
    expect(pickKeep(source("flac", "flac", 900), "192k")).toBeNull();
    expect(pickKeep(source("alac", MP4, 900), "192k")).toBeNull();
    // Тихая запись: битрейт ниже порога, но это всё равно lossless.
    expect(pickKeep(source("flac", "flac", 100), "128k")).toBeNull();
  });

  test("Opus не перекодируется при любом битрейте", () => {
    expect(pickKeep(source("opus", "ogg", 96), "128k")?.ext).toBe("opus");
    expect(pickKeep(source("opus", "ogg", 256), "128k")?.ext).toBe("opus");
  });

  test("MP3, AAC и Vorbis судятся по одному порогу", () => {
    for (const [codec, container, ext] of [
      ["mp3", "mp3", "mp3"],
      ["aac", MP4, "m4a"],
      ["vorbis", "ogg", "ogg"],
    ]) {
      expect(pickKeep(source(codec, container, 191), "128k")?.ext).toBe(ext);
      expect(pickKeep(source(codec, container, 192), "128k")).toBeNull();
    }
  });

  test("порог считается от подобранного битрейта Opus", () => {
    expect(pickKeep(source("aac", MP4, 256), "192k")?.ext).toBe("m4a");
    expect(pickKeep(source("aac", MP4, 256), "128k")).toBeNull();
  });

  test("то, что нельзя отдать как есть, конвертируется", () => {
    expect(pickKeep(source("wmav2", "asf", 96), "128k")).toBeNull();
    expect(pickKeep(source("aac", "aac", 96), "128k")).toBeNull();
    expect(pickKeep(source("opus", "matroska,webm", 96), "128k")).toBeNull();
    expect(pickKeep({ ...source("aac", MP4, 96), hasVideo: true }, "128k")).toBeNull();
    expect(pickKeep(source("mp3", "mp3", null), "128k")).toBeNull();
  });
});

test("audioMime берёт тип из расширения сохранённого файла", () => {
  expect(audioMime("storage/audio/a.opus")).toBe("audio/ogg");
  expect(audioMime("storage/audio/a.mp3")).toBe("audio/mpeg");
  expect(audioMime("storage/audio/a.m4a")).toBe("audio/mp4");
});

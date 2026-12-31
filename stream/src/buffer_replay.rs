//! Deterministic playback-clock replay of the same encoded segments. No real
//! sleeping or network access, and no feedback for the unselected route.
use super::*;
use std::path::PathBuf;
use std::process::Command;

fn segment_sizes() -> Vec<u64> {
    let ffmpeg = std::env::var_os("TOGATA_TEST_FFMPEG")
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../.tools/engine/ffmpeg/ffmpeg.exe")
        });
    // FFmpeg emits the actual segment lengths in a single-file HLS index.
    let output = Command::new(ffmpeg)
        .args([
            "-hide_banner",
            "-nostdin",
            "-loglevel",
            "error",
            "-y",
            "-f",
            "lavfi",
            "-i",
            "testsrc2=size=640x360:rate=12",
            "-t",
            "80",
            "-an",
            "-c:v",
            "libx264",
            "-g",
            "24",
            "-threads",
            "1",
            "-preset",
            "ultrafast",
            "-b:v",
            "800k",
            "-minrate",
            "800k",
            "-maxrate",
            "800k",
            "-bufsize",
            "800k",
            "-x264-params",
            "nal-hrd=cbr:scenecut=0",
            "-f",
            "hls",
            "-hls_time",
            "2",
            "-hls_playlist_type",
            "vod",
            "-hls_flags",
            "single_file",
            "-hls_segment_filename",
            if cfg!(windows) { "NUL" } else { "/dev/null" },
            "pipe:1",
        ])
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let manifest = std::str::from_utf8(&output.stdout)
        .unwrap()
        .rsplit("#EXTM3U")
        .next()
        .unwrap();
    let sizes: Vec<u64> = manifest
        .lines()
        .filter_map(|line| line.strip_prefix("#EXT-X-BYTERANGE:"))
        .map(|range| range.split_once('@').unwrap().0.parse().unwrap())
        .collect();
    assert_eq!(sizes.len(), 40);
    sizes
}

#[derive(Default, Debug)]
struct Results {
    stalls: usize,
    wait_ms: u128,
    switches: usize,
}

#[test]
fn same_video_header_latency_bandwidth_drop_and_recovery() {
    let sizes = segment_sizes();
    let replay = |adaptive: bool, profile: &str| {
        let mut result = Results::default();
        let mut rates = SegmentRates::default();
        let mut now = Instant::now();
        let mut reserve = Duration::ZERO;
        let mut last = None;
        let speed = if profile == "double" { 2.0 } else { 1.0 };
        for (index, &bytes) in sizes.iter().enumerate() {
            let playing = index >= 2;
            let observation = (adaptive && playing).then(|| {
                let mut sample =
                    PlaybackBuffer::update(None, reserve.as_secs_f64() * speed, speed).unwrap();
                sample.at = now;
                sample
            });
            let direct = rates.choose(now, observation).unwrap_or(false);
            if last.is_some_and(|previous| previous != direct) {
                result.switches += 1;
            }
            last = Some(direct);
            // Kilobytes per second by segment. The system path wins every
            // header race. Only a complete body reveals its real capacity.
            let paths = match profile {
                "fast_header" => [60, 180],
                "drop" if index < 10 => [55, 175],
                "drop" if index < 27 => [195, 71],
                "drop" => [155, 175],
                "double" => [230, 202],
                "jitter" if index % 2 == 0 => [112, 120],
                "jitter" => [120, 112],
                _ => unreachable!(),
            };
            let rate = paths[usize::from(direct)] * 1000;
            let elapsed = Duration::from_secs_f64(bytes as f64 / rate as f64)
                + Duration::from_millis(if direct { 80 } else { 10 });
            if playing {
                if elapsed > reserve {
                    result.stalls += 1;
                    result.wait_ms += (elapsed - reserve).as_millis();
                }
                reserve = reserve.saturating_sub(elapsed);
            }
            reserve += Duration::from_secs_f64(2.0 / speed);
            now += elapsed;
            rates.record(direct, bytes, 2.0, elapsed, now);
        }
        result
    };
    for profile in ["fast_header", "drop", "double", "jitter"] {
        let before = replay(false, profile);
        let after = replay(true, profile);
        println!("{profile}: P0 {before:?} P1 {after:?}");
        if profile == "drop" {
            assert!(after.stalls < before.stalls && after.wait_ms < before.wait_ms);
        }
        assert!(after.wait_ms <= before.wait_ms && after.switches <= 3);
    }
}

package platform

import rl "vendor:raylib"

time :: proc() -> f64 {
    return rl.GetTime()
}

frame_time :: proc() -> f32 {
    return rl.GetFrameTime()
}

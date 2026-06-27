package painters

import "vendor:sdl3/ttf"
import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:math/rand"
import "vendor:sdl3"
import "core:c"
import "core:slice"
import TIME "core:time"
import "core:sort"
import queue "core:container/queue"

// Timestamp in SDL time (nanosecond precision).
SDL_Time :: distinct u64
// Duration in nanoseconds.
SDL_Duration :: distinct i64

@(require_results)
get_time :: #force_inline proc "contextless" () -> SDL_Time {
	return cast(SDL_Time)sdl3.GetTicksNS()
}

@(require_results)
get_duration :: #force_inline proc "contextless" (start, end : SDL_Time) -> SDL_Duration {
	return cast(SDL_Duration)end - cast(SDL_Duration)start
}

@(require_results)
get_duration_ms32 :: #force_inline proc "contextless" (start, end : SDL_Time) -> f32 {
	return cast(f32)(end - start) / cast(f32)sdl3.NS_PER_MS
}

@(require_results)
duration_from_ms :: #force_inline proc "contextless" (ms : f64) -> SDL_Duration {
	return cast(SDL_Duration)(ms * sdl3.NS_PER_MS)
}

@(require_results)
duration_to_ms :: #force_inline proc "contextless" (duration : SDL_Duration) -> f64 {
	return cast(f64)duration / cast(f64)sdl3.NS_PER_MS
}

@(require_results)
duration_to_ms32 :: #force_inline proc "contextless" (duration : SDL_Duration) -> f32 {
	return cast(f32)duration / cast(f32)sdl3.NS_PER_MS
}

Game :: struct {
	window : ^sdl3.Window,
	renderer : ^sdl3.Renderer,
	background_texture : ^sdl3.Texture,
	canvas : Game_Canvas,
	text_engine : ^ttf.TextEngine,
	clock_text : ^ttf.Text,
	keyboard : []bool,
	iterate_time : SDL_Time,
	game_time : SDL_Duration,
	time_per_logic_tick : SDL_Duration,
	dt_accumulator : SDL_Duration,
	players : [dynamic]Player,
	player_configs : [dynamic]Player_Config,
	entities : [dynamic]Entity,
	window_size : [2]i32,
	window_size_valid : bool,
	canvas_render_size : [2]i32,
}

Game_Canvas :: struct {
	size : [2]i32,
	// Contains the logical canvas content. Each pixel is the 1-based
	// player index. 0 means that the pixel is unoccupied.
	canvas : []u8,
	pixel_data : [][4]u8,
}

init_canvas :: proc(canvas : ^Game_Canvas, width, height : i32) {
	size := cast(int)width * cast(int)height
	canvas.size = { width, height }
	if len(canvas.canvas) == size {
		return
	}
	delete(canvas.canvas)
	delete(canvas.pixel_data)
	canvas.canvas = make([]u8, size)
	canvas.pixel_data = make([][4]u8, size)
}

clear_canvas :: proc(canvas : ^Game_Canvas) {
	slice.zero(canvas.canvas)
	slice.fill(canvas.pixel_data, [4]u8 { 255, 255, 255, 255 })
}

Player :: struct {
	hp:             int,
	pos:            [2]f32,
	render_pos :    [2]f32,
	// Total amount of coverage this player currently has on the canvas.
	coverage_score : i32,
	direction_deg : f32,
	reload_counter: f32,
	bullet_decay:   f32,
	dash_counter:   f32,
	ai_state : Player_AI_State,
	ai_wiggle_phase : SDL_Duration,
	// How long it will take until the AI makes the next decision.
	ai_next_decision_time : SDL_Duration,
	ai_target_direction_deg : f32,
	collision_state : Collision_State,
	collision_progress : f32, // 0..1
}

Collision_State :: enum {
	none,
	bouncing,
	recovering,
}

Player_AI_State :: enum {
	Idle,
	Straight,
	Turn,
	Wiggle,
}

Player_Config :: struct {
	controller : Player_Controller,
	sidebar_text : ^ttf.Text,
	result_window_text : ^ttf.Text,
	left_key_scancode, right_key_scancode : sdl3.Scancode,
	brush_color : [4]u8,
	portrait_texture : ^sdl3.Texture,
}

Player_Controller :: enum {
	Disabled,
	Player,
	Computer,
}

EntityType :: enum {
	PLAYER,
	ENEMY,
	PROJECTILE,
}

Entity :: struct {
	type:           EntityType,
	hp:             int,
	pos:            [2]f32,
	vel:            [2]f32,
	reload_counter: f32,
	bullet_decay:   f32,
	dash_counter:   f32,
}

render_brush_shadow :: proc(entity : ^Player, player_config : ^Player_Config, game : ^Game, shadow_size_factor : f32) {
	// Placeholder
	sdl3.SetRenderDrawColor(game.renderer, 0, 0, 0, 127)
	sdl3.SetRenderDrawBlendMode(game.renderer, { .BLEND })
	sdl3.RenderFillRect(
		game.renderer,
		&sdl3.FRect { x = entity.render_pos.x - 16 * shadow_size_factor, y = entity.render_pos.y, w = 32 * shadow_size_factor, h = 16 * shadow_size_factor },
	)
}

arrow_blink_period_ms :: 500
arrow_distance_from_brush :: 20

render_player :: proc(entity : ^Player, player_config : ^Player_Config, game : ^Game) {

	entity.render_pos = entity.pos * linalg.array_cast(game.canvas_render_size, f32) / linalg.array_cast(game.canvas.size, f32)
	entity.render_pos.y += TOPBAR_HEIGHT
	// The shadow gets smaller when we're in the bouncing state.
	shadow_size_factor : f32 = 1.0
	// Offset y coordinate if player is currently bouncing.
	y_offset : f32 = 0
	if entity.collision_state == .bouncing {
		// Scale the bounce phase from 0 .. 1 to 0 .. PI so that
		// we can use it as argument for sin.
		bounce_phase := entity.collision_progress * math.PI
		bounce_amount := math.sin(bounce_phase) // range 0 .. 1
		bounce_height_px :: -100
		y_offset = bounce_height_px * bounce_amount // range 0 .. bounce_height_px
		shadow_preak_size_reduction :: 0.5
		shadow_size_factor = 1.0 - bounce_amount * shadow_preak_size_reduction
	}
	// Shadow first.
	render_brush_shadow(entity, player_config, game, shadow_size_factor)
	sdl3.RenderTexture(
		game.renderer,
		brush_texture,
		nil,
		&sdl3.FRect { entity.render_pos.x - 16, entity.render_pos.y - 16 + y_offset, 32, 32 }
	)
	if entity.collision_state != .bouncing {
		// Draw directional arrow.
		// Figure out the blink phase first.
		blink_period : SDL_Duration = duration_from_ms(arrow_blink_period_ms)
		blink_phase : SDL_Duration = game.game_time % blink_period
		source_rect : sdl3.FRect = ---
		if blink_phase < blink_period / 2 {
			source_rect = { 0, 0, 32, 32 }
		} else {
			source_rect = { 32, 0, 32, 32 }
		}
		// Calculate the target rectangle.
		angle_rad := entity.direction_deg * math.PI / 180.0
		arrow_target_size :: 22.0
		arrow_pos_x := entity.render_pos.x + math.cos(angle_rad) * arrow_distance_from_brush - arrow_target_size / 2
		arrow_pos_y := entity.render_pos.y + math.sin(angle_rad) * arrow_distance_from_brush - arrow_target_size / 2
		dest_rect := sdl3.FRect { arrow_pos_x, arrow_pos_y, arrow_target_size, arrow_target_size }
		sdl3.RenderTextureRotated(game.renderer, arrow_texture, &source_rect, &dest_rect, cast(f64)entity.direction_deg, &sdl3.FPoint { arrow_target_size / 2, arrow_target_size / 2 }, .NONE)
	}
}

render_entity :: proc(entity: ^Entity, game: ^Game) {
	fx := cast(f32)game.canvas_render_size.x / cast(f32)game.canvas.size.x
	fy := cast(f32)game.canvas_render_size.y / cast(f32)game.canvas.size.y
	switch entity.type {
	case .PLAYER:
		sdl3.SetRenderDrawColor(game.renderer, 255, 0, 255, 0)
		sdl3.RenderRect(
			game.renderer,
			&sdl3.FRect{x = entity.pos.x * fx, y = entity.pos.y * fy, w = 10, h = 10},
		)
	case .ENEMY:
		sdl3.SetRenderDrawColor(game.renderer, 0, 255, 255, 0)
		sdl3.RenderRect(
			game.renderer,
			&sdl3.FRect{x = entity.pos.x * fx, y = entity.pos.y * fy, w = 10, h = 10},
		)
	case .PROJECTILE:
		sdl3.SetRenderDrawColor(game.renderer, 0, 0, 0, 0)
		sdl3.RenderPoint(game.renderer, entity.pos.x * fx, entity.pos.y * fy)
	}
}

find_entity :: proc(type: EntityType, game: ^Game) -> ^Entity {
	for _, i in game.entities {
		if game.entities[i].type == type {
			return &game.entities[i]
		}
	}
	return nil
}

UI_MASK_BACKCOLOR_R :: 100
UI_MASK_BACKCOLOR_G :: 90
UI_MASK_BACKCOLOR_B :: 80

render_topbar :: proc(game : ^Game) {
	renderer := game.renderer
	topbar_rect := sdl3.FRect {
		x = 0,
		y = 0,
		w = cast(f32)game.canvas_render_size.x,
		h = TOPBAR_HEIGHT
	}
	sdl3.SetRenderDrawColor(game.renderer, UI_MASK_BACKCOLOR_R, UI_MASK_BACKCOLOR_G, UI_MASK_BACKCOLOR_B, 255)
	sdl3.RenderFillRect(game.renderer, &topbar_rect)
	remaining_duration := get_remaining_game_duration(game)
	buf : [20]u8
	text := format_remaining_game_time(buf[:], remaining_duration)
	ttf.SetTextString(game.clock_text, transmute(cstring)raw_data(text), len(text))
	w, h : c.int
	ttf.GetTextSize(game.clock_text, &w, &h)
	text_x := cast(f32)((game.canvas_render_size.x - w) / 2)
	text_y := cast(f32)((TOPBAR_HEIGHT - h) / 2)
	render_text_with_shadow(game.clock_text, text_x, text_y)
}

get_remaining_game_duration :: proc(game : ^Game) -> SDL_Duration {
	GAME_TIME_MS :: 90_000
	//GAME_TIME_MS :: 1_000 // For testing
	remaining : SDL_Duration = duration_from_ms(GAME_TIME_MS) - game.game_time
	if remaining < 0 {
		return 0
	} else {
		return remaining
	}
}

// Format remaining game duration as "mm:ss".
format_remaining_game_time :: proc(buf : []u8, duration : SDL_Duration) -> string {
	// This only works because the core library's duration definition is compatible with SDL.
	core_time_duration := cast(TIME.Duration)duration
	hr, min, sec := TIME.clock_from_duration(core_time_duration)
	return fmt.bprintf(buf, "%2v:%2v", min, sec)
}

get_sorted_player_indices :: proc(indices : ^[4]int, game : ^Game) {
	less :: proc(a : int, b : int, data : rawptr) -> bool {
		game := cast(^Game)data
		return game.players[a].coverage_score < game.players[b].coverage_score
	}
	for i in 0 ..< len(indices) {
		indices[i] = i
	}
	slice.sort_by_with_data(indices[:], less, cast(rawptr)game)
}

render_sidebar :: proc(game : ^Game) {
	renderer := game.renderer
	rect := sdl3.FRect {
		x = cast(f32)(game.window_size.x - SIDEBAR_WIDTH),
		y = 0,
		w = SIDEBAR_WIDTH,
		h = cast(f32)game.window_size.y
	}
	sdl3.SetRenderDrawColor(game.renderer, UI_MASK_BACKCOLOR_R, UI_MASK_BACKCOLOR_G, UI_MASK_BACKCOLOR_B, 255)
	sdl3.RenderFillRect(game.renderer, &rect)

	// Calculate the score of the best player, so that we can determine the score bar size.
	indices : [4]int
	get_sorted_player_indices(&indices, game)
	max_score := game.players[indices[len(game.players)-1]].coverage_score
	if max_score == 0 {
		max_score = 1
	}

	// Render each player.
	for i in 0 ..< len(indices) {
		player_index := indices[len(indices) - 1 - i]
		player := game.players[player_index]
		player_config := game.player_configs[player_index]
		y := SIDEBAR_PADDING + i * (SIDEBAR_PORTRAIT_WIDTH + SIDEBAR_SCORE_BAR_HEIGHT + SIDEBAR_PADDING)
		// Portrait.
		portrait_rect := sdl3.FRect {
			x = rect.x + SIDEBAR_PADDING,
			y = cast(f32)y,
			w = SIDEBAR_PORTRAIT_WIDTH,
			h = SIDEBAR_PORTRAIT_WIDTH,
		}
		sdl3.SetRenderDrawColor(game.renderer, 255, 255, 255, 255)
		sdl3.RenderFillRect(game.renderer, &portrait_rect)
		sdl3.RenderTexture(game.renderer, player_config.portrait_texture, nil, &portrait_rect)
		// Score bar
		score := player.coverage_score
		score_bar_rect := sdl3.FRect {
			x = portrait_rect.x,
			y = portrait_rect.y + SIDEBAR_PORTRAIT_WIDTH,
			w = SIDEBAR_PORTRAIT_WIDTH,
			h = SIDEBAR_SCORE_BAR_HEIGHT,
		}
		// Background
		sdl3.SetRenderDrawColor(game.renderer, 0, 0, 0, 255)
		sdl3.RenderFillRect(game.renderer, &score_bar_rect)
		// Border
		sdl3.SetRenderDrawColor(game.renderer, player_config.brush_color.r, player_config.brush_color.g, player_config.brush_color.b, player_config.brush_color.a)
		sdl3.RenderRect(game.renderer, &score_bar_rect)
		// Fill bar based on score percentage.
		score_percentage := cast(f32)score / cast(f32)max_score
		filled_bar_part_rect := score_bar_rect
		filled_bar_part_rect.x += 2
		filled_bar_part_rect.y += 2
		filled_bar_part_rect.w -= 4
		filled_bar_part_rect.h -= 4
		filled_bar_part_rect.w = filled_bar_part_rect.w * score_percentage
		sdl3.RenderFillRect(game.renderer, &filled_bar_part_rect)
		// The text.
		text := player_config.sidebar_text
		buf : [10]u8
		s := fmt.bprintf(buf[:], "%.0f %%", score_percentage * 100.0)
		ttf.SetTextString(text, cast(cstring)raw_data(s), len(s))
		// Center text horizontally in score_bar_rect.
		text_w, text_h : c.int
		ttf.GetTextSize(text, &text_w, &text_h)
		text_x := score_bar_rect.x + (score_bar_rect.w - cast(f32)text_w) / 2
		text_y := score_bar_rect.y - 3
		// Draw text
		render_text_with_shadow(text, text_x, text_y)
	}
}

render_result_window :: proc(game : ^Game) {
	RESULT_WINDOW_W :: 500
	RESULT_WINDOW_H :: 300
	RESULT_WINDOW_BORDER :: 5
	RESULT_WINDOW_MARGIN :: 10
	RESULT_WINDOW_SPACING_BETWEEN_PORTRAITS :: 5
	result_window_size := [2]i32 { RESULT_WINDOW_W, RESULT_WINDOW_H }
	result_window_pos := (game.window_size - result_window_size) / 2
	result_window_rect := sdl3.FRect {
		auto_cast result_window_pos.x,
		auto_cast result_window_pos.y,
		auto_cast result_window_size.x,
		auto_cast result_window_size.y
	}
	sdl3.SetRenderDrawColor(game.renderer, 200, 100, 0, 255)
	sdl3.RenderFillRect(game.renderer, &result_window_rect)
	result_window_rect.x += RESULT_WINDOW_BORDER
	result_window_rect.y += RESULT_WINDOW_BORDER
	result_window_rect.w -= 2 * RESULT_WINDOW_BORDER
	result_window_rect.h -= 2 * RESULT_WINDOW_BORDER
	sdl3.SetRenderDrawColor(game.renderer, 255, 255, 255, 255)
	sdl3.RenderFillRect(game.renderer, &result_window_rect)

	// Calculate the score of the best player, so that we can determine the score bar size.
	indices : [4]int
	get_sorted_player_indices(&indices, game)
	max_score := game.players[indices[len(game.players)-1]].coverage_score
	if max_score == 0 {
		max_score = 1
	}

	// Layout portraits
	available_h := result_window_size.y - 2 * RESULT_WINDOW_BORDER - 2 * RESULT_WINDOW_MARGIN
	num_portraits := cast(i32)len(game.player_configs)
	num_spacings := num_portraits - 1
	available_for_portraits := available_h - num_spacings * RESULT_WINDOW_SPACING_BETWEEN_PORTRAITS
	portrait_size := available_for_portraits / num_portraits
	y0 := result_window_pos.y + RESULT_WINDOW_BORDER + RESULT_WINDOW_MARGIN
	portrait_x := result_window_pos.x + RESULT_WINDOW_BORDER + RESULT_WINDOW_MARGIN
	bar_x := portrait_x + portrait_size + RESULT_WINDOW_SPACING_BETWEEN_PORTRAITS
	bar_r := result_window_pos.x + result_window_size.x - RESULT_WINDOW_BORDER - RESULT_WINDOW_MARGIN
	bar_w := bar_r - bar_x
	// Draw portraits
	for i in 0 ..< cast(i32)len(indices) {
		player_index := indices[len(indices) - 1 - i]
		player := game.players[player_index]
		player_config := game.player_configs[player_index]
		y := y0 + i * (RESULT_WINDOW_SPACING_BETWEEN_PORTRAITS + portrait_size)
		portrait_rect := sdl3.FRect {
			x = auto_cast portrait_x,
			y = auto_cast y,
			w = auto_cast portrait_size,
			h = auto_cast portrait_size
		}
		sdl3.SetRenderDrawColor(game.renderer, 0, 0, 0, 255)
		sdl3.RenderRect(game.renderer, &portrait_rect)
		sdl3.RenderTexture(game.renderer, player_config.portrait_texture, nil, &portrait_rect)
		// Score bar
		score_bar_rect := sdl3.FRect {
			x = auto_cast bar_x,
			y = auto_cast y,
			w = auto_cast bar_w,
			h = auto_cast portrait_size
		}
		sdl3.SetRenderDrawColor(game.renderer, 0, 0, 0, 255)
		sdl3.RenderFillRect(game.renderer, &score_bar_rect)
		sdl3.SetRenderDrawColor(game.renderer, player_config.brush_color.r, player_config.brush_color.g, player_config.brush_color.b, 255)
		sdl3.RenderRect(game.renderer, &score_bar_rect)
		score_bar_rect.x += 2
		score_bar_rect.y += 2
		score_bar_rect.w -= 4
		score_bar_rect.h -= 4
		relative_score := cast(f32)player.coverage_score / cast(f32)max_score
		score_bar_rect.w *= relative_score
		sdl3.RenderFillRect(game.renderer, &score_bar_rect)
		// Text
		text := player_config.result_window_text
		buf : [20]u8
		s := fmt.bprintf(buf[:], "%v", player.coverage_score)
		ttf.SetTextString(text, auto_cast raw_data(s), len(s))
		text_w, text_h : c.int
		ttf.GetTextSize(text, &text_w, &text_h)
		text_x := cast(f32)(bar_x + (bar_w - text_w) / 2)
		text_y := cast(f32)(y + (portrait_size - text_h) / 2)
		render_text_with_shadow(text, text_x, text_y)
	}
}

render_text_with_shadow :: proc(text : ^ttf.Text, x, y : f32) {
	// Draw text (shadow first)
	shadow_offset :: 1
	ttf.SetTextColor(text, 0, 0, 0, 160)
	if (!ttf.DrawRendererText(text, x + shadow_offset, y + shadow_offset)) {
		error := sdl3.GetError()
		panic("TTF")
	}
	ttf.SetTextColor(text, 255, 255, 255, 255)
	ttf.DrawRendererText(text, x, y)
}

turn_rate_deg_per_ms :: 0.18
base_speed_units_per_ms :: 0.15
brush_radius :: 18

update_player :: proc(game : ^Game, player_index : int) {
	player_config := &game.player_configs[player_index]
	if player_config.controller == .Disabled {
		return
	}
	player := &game.players[player_index]
	dt := game.time_per_logic_tick
	// Keyboard input.
	if player.collision_state != .bouncing {
		if player_config.controller == .Player {
			change := 0
			if game.keyboard[player_config.left_key_scancode] { change -= 1 }
			if game.keyboard[player_config.right_key_scancode] { change += 1 }
			apply_directional_input(player, change, dt)
		} else if player_config.controller == .Computer {
			update_ai_controlled_player(player, player_config, game)
		}
	}
	// Calculate direction vector
	dir : [2]f32
	direction_rad := player.direction_deg * math.PI / 180.0
	dir.x = math.cos(direction_rad)
	dir.y = math.sin(direction_rad)
	// Move player.
	speed_units_per_ms : f32 = base_speed_units_per_ms
	if player.collision_state == .recovering {
		speed_units_per_ms *= 0.25
	}
	player.pos += dir * speed_units_per_ms * duration_to_ms32(dt)
	// Keep it in the map.
	player.pos.x = clamp(player.pos.x, 10, cast(f32)game.canvas.size.x - 10)
	player.pos.y = clamp(player.pos.y, 10, cast(f32)game.canvas.size.y - 10)
	// Update collision
	#partial switch player.collision_state {
	case .bouncing:
		// Continue collision.
		collision_bounce_time_ms :: 1000.0
		player.collision_progress += duration_to_ms32(dt) / collision_bounce_time_ms
		if player.collision_progress >= 1.0 {
			// Bounce has completed - go to recovery.
			player.collision_progress = 0
			player.collision_state = .recovering
		}
	case .recovering:
		collision_recovery_time_ms :: 2000.0
		player.collision_progress += duration_to_ms32(dt) / collision_recovery_time_ms
		if player.collision_progress >= 1.0 {
			// Collision has "completed".
			player.collision_state = .none
		}
	}
	// Check for collision with other players.
	if player.collision_state != .bouncing {
		for &candidate, i in game.players {
			if &candidate == player { continue }
			if candidate.collision_state == .bouncing { continue } // Candidate is already colliding.
			collision_distance_squared : f32 = 4 * brush_radius * brush_radius
			d := candidate.pos - player.pos
			distance_squared := d.x * d.x + d.y * d.y
			if distance_squared < collision_distance_squared {
				// Activate collision.
				player.collision_state = .bouncing
				player.collision_progress = 0
				candidate.collision_state = .bouncing
				candidate.collision_progress = 0
				// Immediately set the direction of both players away from the contact point.
				player.direction_deg = math.atan2(d.y, d.x) * 180.0 / math.PI + 180.0
				for player.direction_deg >= 360.0 {
					player.direction_deg -= 360.0
				}
				candidate.direction_deg = player.direction_deg + 180.0
				for candidate.direction_deg >= 360.0 {
					candidate.direction_deg -= 360.0
				}
				// TODO: Collision effect.
				// TODO: Break out of the candidate loop?
			}
		}
	}
	// Paint background around the player.
	if player.collision_state != .bouncing {
		brush_color := player_config.brush_color
		paint_brush(game, player_index, cast(i32)player.pos.x, cast(i32)player.pos.y)
	}
}

update_ai_controlled_player :: proc(player : ^Player, player_config : ^Player_Config, game : ^Game) {
	dt := game.time_per_logic_tick
	start_turn :: proc(player : ^Player, player_config : ^Player_Config, game : ^Game) {
		// Choose whether we choose the target direction completely randomly,
		// or whether we use some strategy.
		ai_turn_choice :: enum {
			random,
			towards_canvas_center,
		}
		choice := rand.choice_enum(ai_turn_choice)
		switch choice {
			case .random:
			// Select target direction randomly.
			player.ai_target_direction_deg = rand.float32_range(0, 360.0)
			// Only go in random directions for a short time.
			player.ai_next_decision_time = duration_from_ms(rand.float64_range(1000, 2000))
		case .towards_canvas_center:
			// Move from the current position towards the center of the canvas,
			// but add a bit of a random angle to it.
			canvas_center := [2]f32 { cast(f32)game.canvas.size.x / 2.0, cast(f32)game.canvas.size.y / 2.0 }
			MAX_RANDOM_ANGLE_OFFSET :: 30.0
			// Calculate angle towards center.
			dir := canvas_center - player.pos
			angle_to_center := math.atan2(dir.y, dir.x) * 180.0 / math.PI
			// Add random offset.
			angle_offset := rand.float32_range(-MAX_RANDOM_ANGLE_OFFSET, MAX_RANDOM_ANGLE_OFFSET)
			player.ai_target_direction_deg = angle_to_center + angle_offset
			// Move longer if we use this strategy.
			player.ai_next_decision_time = duration_from_ms(rand.float64_range(2000, 5000))
		case:
			unreachable()
		}
		player.ai_state = .Turn
	}
	switch player.ai_state {
	case .Idle:
		player.ai_next_decision_time = duration_from_ms(rand.float64_range(1000, 2500))
		player.ai_state = .Straight
	case .Straight:
		if player.ai_next_decision_time <= 0 {
			start_turn(player, player_config, game)
		} else {
			player.ai_next_decision_time -= dt
		}
	case .Turn:
		diff_deg := player.ai_target_direction_deg - player.direction_deg
		max_diff_deg : f32 = turn_rate_deg_per_ms * duration_to_ms32(dt)
		diff_deg = clamp(diff_deg, -max_diff_deg, max_diff_deg)
		TURN_COMPLETION_EPSILON :: 0.01
		if abs(diff_deg) < TURN_COMPLETION_EPSILON {
			// Turn completed.
			player.ai_state = .Wiggle
			player.ai_wiggle_phase = 0
		} else {
			player.direction_deg += diff_deg
		}
	case .Wiggle:
		if player.ai_next_decision_time <= 0 {
			// Make next AI decision.
			start_turn(player, player_config, game)
		} else {
			// Continue current AI decision.
			WIGGLE_PERIOD_MS :: 1000
			wiggle_period := duration_from_ms(WIGGLE_PERIOD_MS)
			wiggle_phase : SDL_Duration = player.ai_wiggle_phase % wiggle_period
			if wiggle_phase < wiggle_period / 2 {
				// Wiggle left
				apply_directional_input(player, -1, dt)
			} else {
				// Wiggle right
				apply_directional_input(player, 1, dt)
			}
			player.ai_next_decision_time -= dt
			player.ai_wiggle_phase += dt
		}
	}
}

apply_directional_input :: proc(player : ^Player, change : int, dt : SDL_Duration) {
	change_deg := duration_to_ms32(dt) * turn_rate_deg_per_ms * cast(f32)change
	player.direction_deg += change_deg
	// Handle directional overflow/underflow.
	for player.direction_deg < 0 {
		player.direction_deg += 360.0
	}
	for player.direction_deg >= 360.0 {
		player.direction_deg -= 360.0
	}
}

update_entity :: proc(entity: ^Entity, game: ^Game) {
	dt := f32(game.time_per_logic_tick)
	switch entity.type {
	case .PLAYER:
		dir := [2]f32{0, 0}
		if b8(game.keyboard[sdl3.Scancode.UP   ]) | b8(game.keyboard[sdl3.Scancode.W]) { dir.y -= 1 }
		if b8(game.keyboard[sdl3.Scancode.DOWN ]) | b8(game.keyboard[sdl3.Scancode.S]) { dir.y += 1 }
		if b8(game.keyboard[sdl3.Scancode.LEFT ]) | b8(game.keyboard[sdl3.Scancode.A]) { dir.x -= 1 }
		if b8(game.keyboard[sdl3.Scancode.RIGHT]) | b8(game.keyboard[sdl3.Scancode.D]) { dir.x += 1 }
		dir = linalg.normalize0(dir)
		entity.pos += dir * 0.2 * dt
		// Dash
		if b8(game.keyboard[sdl3.Scancode.LSHIFT]) && entity.dash_counter == 0 && dir != 0 {
			entity.vel = dir * 5.0
			entity.dash_counter += 150
		} else {
			entity.dash_counter = max(entity.dash_counter - dt, 0)
		}
		entity.pos += entity.vel * dt
		entity.vel -= entity.vel * 0.9999 / dt
		// Keep it in the map
		entity.pos.x = clamp(entity.pos.x, 0, cast(f32)game.canvas.size.x - 10)
		entity.pos.y = clamp(entity.pos.y, 0, cast(f32)game.canvas.size.y - 10)
	case .ENEMY:
		// Towards player
		player := find_entity(.PLAYER, game)
		if player == nil { return }
		dir := player.pos - entity.pos
		dir = linalg.normalize0(dir)
		entity.pos += dir * 0.12 * dt
		// Away from other enemies
		for _, i in game.entities {
			if game.entities[i].type == .ENEMY && entity != &game.entities[i] {
				edir := entity.pos - game.entities[i].pos
				dis  := linalg.length(edir)
				if dis > 0 {
					entity.pos += edir * (1. / (dis * dis)) * 0.1 * dt
				}
			}
		}
		// Shoot
		if entity.reload_counter <= 0 {
			append(
				&game.entities,
				Entity{
					type = .PROJECTILE,
					pos = entity.pos,
					vel = 0.5 * dir,
					hp = 1,
					bullet_decay = 750,
				},
			)
			entity.reload_counter = 1000
		} else {
			entity.reload_counter -= dt
		}
	case .PROJECTILE:
		entity.pos += entity.vel * dt
		entity.bullet_decay -= 1.0 * dt
		if entity.bullet_decay < 0 {
			entity.hp = 0
		} else {
			player := find_entity(.PLAYER, game)
			if player == nil { return }
			if player.pos.x < entity.pos.x && entity.pos.x < player.pos.x + 10 && player.pos.y < entity.pos.y &&
			   entity.pos.y < player.pos.y + 10 {
				player.hp -= 1
				fmt.printf("HIT (HP: {})\n", player.hp)
				entity.hp = 0
			}
		}
	}
}

paint_brush :: proc(game : ^Game, player_index : int, x, y : i32) {
	r : i32 = brush_radius
	canvas_data := cast(u8)(player_index + 1)
	pixel_data := game.player_configs[player_index].brush_color
	width := game.canvas.size.x
	height := game.canvas.size.y
	for dy := -r; dy <= r; dy += 1 {
		pixel_y := y + dy
		if pixel_y < 0 || pixel_y >= height {
			continue
		}
		for dx := -r; dx <= r; dx += 1 {
			if (dx*dx + dy*dy <= r*r) {
				pixel_x := x + dx
				if pixel_x < 0 || pixel_x >= width {
					continue
				}
				linear_offset := pixel_y * width + pixel_x
				old_player := game.canvas.canvas[linear_offset]
				if old_player == canvas_data {
					// No change.
					continue
				}
				if old_player != 0 {
					// Subtract this pixel from the old player's score.
					old_player_index := old_player - 1
					game.players[old_player_index].coverage_score -= 1
				}
				game.canvas.canvas[linear_offset] = canvas_data
				game.canvas.pixel_data[linear_offset] = pixel_data
				game.players[player_index].coverage_score += 1
			}
		}
	}
}

SDL_AppMain :: proc(argc : i32, argv : [^]cstring) {
	sdl3.EnterAppMainCallbacks(argc, argv, SDL_AppInit, SDL_AppIterate, SDL_AppEvent, SDL_AppQuit)
}

brush_texture : ^sdl3.Texture
arrow_texture : ^sdl3.Texture
portrait1_texture : ^sdl3.Texture
portrait2_texture : ^sdl3.Texture
portrait3_texture : ^sdl3.Texture
portrait4_texture : ^sdl3.Texture
game : Game

DEFAULT_CANVAS_WIDTH :: 800
DEFAULT_CANVAS_HEIGHT :: 600

SDL_AppInit :: proc "cdecl" (appstate : ^rawptr, argc : i32, argv : [^]cstring) -> sdl3.AppResult {
	context = runtime.default_context()

	assert(sdl3.Init({ .VIDEO }))
	ttf.Init()

	window_w :: DEFAULT_CANVAS_WIDTH + SIDEBAR_WIDTH
	window_h :: TOPBAR_HEIGHT + DEFAULT_CANVAS_HEIGHT

	canvas_size := [2]i32 { DEFAULT_CANVAS_WIDTH, DEFAULT_CANVAS_HEIGHT }

	game.window = sdl3.CreateWindow("SDL3 painters", window_w, window_h, {.RESIZABLE})
	assert(game.window != nil)

	renderer_name : cstring = "software"
	//renderer_name = nil
	game.renderer = sdl3.CreateRenderer(game.window, renderer_name)
	assert(game.renderer != nil)

	assert(sdl3.SetRenderVSync(game.renderer, 1))

	brush_texture = load_texture_from_path(game.renderer, "brush32.png")
	arrow_texture = load_texture_from_path(game.renderer, "arrow32.png")
	portrait1_texture = load_texture_from_path(game.renderer, "portrait1.png")
	portrait2_texture = load_texture_from_path(game.renderer, "portrait2.png")
	portrait3_texture = load_texture_from_path(game.renderer, "portrait3.png")
	portrait4_texture = load_texture_from_path(game.renderer, "portrait4.png")

	// Create the background texture.
	// We specifically use this pixel format so that it's compatible with odin's builtin rgba swizzle fields.
	game.background_texture = sdl3.CreateTexture(game.renderer, .RGBA32, .STREAMING, canvas_size.x, canvas_size.y)
	assert(game.background_texture != nil)

	init_canvas(&game.canvas, canvas_size.x, canvas_size.y)

	// Create text engine.
	game.text_engine = ttf.CreateRendererTextEngine(game.renderer)
	assert(game.text_engine != nil)
	font := ttf.OpenFont("cambriaz.ttf", 24)
	error := sdl3.GetError()
	assert(font != nil)

	tickrate_hz :: 240
	game.time_per_logic_tick = sdl3.NS_PER_SECOND / tickrate_hz
	game.players = make([dynamic]Player)
	game.player_configs = make([dynamic]Player_Config)
	game.entities = make([dynamic]Entity)

	game.clock_text = ttf.CreateText(game.text_engine, font, "", 0)

	append(&game.players, Player {})
	append(&game.player_configs, Player_Config { controller = .Player, brush_color = { 255, 70, 210, 255 }, left_key_scancode = .A, right_key_scancode = .D, portrait_texture = portrait1_texture })

	append(&game.players, Player {})
	append(&game.player_configs, Player_Config { controller = .Computer, brush_color = { 255, 200, 40, 255 }, left_key_scancode = .LEFT, right_key_scancode = .RIGHT, portrait_texture = portrait4_texture })

	append(&game.players, Player {})
	append(&game.player_configs, Player_Config { controller = .Computer, brush_color = { 150, 100, 220, 255 }, left_key_scancode = .J, right_key_scancode = .L, portrait_texture = portrait3_texture })

	append(&game.players, Player {})
	append(&game.player_configs, Player_Config { controller = .Computer, brush_color = { 40, 200, 255, 255 }, left_key_scancode = .KP_4, right_key_scancode = .KP_6, portrait_texture = portrait2_texture })

	// game.player_configs[0].brush_color = { 40, 30, 200, 255 }
	// game.player_configs[1].brush_color = { 220, 80, 40, 255 }
	// game.player_configs[2].brush_color = { 0, 0, 0, 255 }
	// game.player_configs[3].brush_color = { 0, 100, 255, 255 }

	for &player_config in game.player_configs {
		player_config.sidebar_text = ttf.CreateText(game.text_engine, font, "", 0)
		assert(player_config.sidebar_text != nil)
		player_config.result_window_text = ttf.CreateText(game.text_engine, font, "", 0)
		assert(player_config.result_window_text != nil)
	}

	game_new(&game)

	append(&game.entities, Entity{type = .ENEMY , pos = { 50.0,  50.0}, hp =  1})
	append(&game.entities, Entity{type = .ENEMY , pos = {100.0, 100.0}, hp =  1})
	append(&game.entities, Entity{type = .ENEMY , pos = {200.0, 200.0}, hp =  1})

	return .CONTINUE
}

load_texture_from_path :: proc(renderer : ^sdl3.Renderer, path : cstring) -> ^sdl3.Texture {
	surface := sdl3.LoadPNG(path)
	assert(surface != nil)
	texture := sdl3.CreateTextureFromSurface(renderer, surface)
	assert(texture != nil)
	return texture
}

game_new :: proc(game : ^Game) {
	// Initialize background with white.
	game.dt_accumulator = 0
	game.game_time = 0

	game.players[0] = Player { pos = { 350.0, 250.0 }, direction_deg = 225.0, hp = 10 }
	game.players[1] = Player { pos = { 450.0, 250.0 }, direction_deg = 315.0, hp = 10 }
	game.players[2] = Player { pos = { 350.0, 350.0 }, direction_deg = 135.0, hp = 10 }
	game.players[3] = Player { pos = { 450.0, 350.0 }, direction_deg = 45.0, hp = 10 }

	clear_canvas(&game.canvas)
}

SIDEBAR_PORTRAIT_WIDTH :: 112
SIDEBAR_SCORE_BAR_HEIGHT :: 24
SIDEBAR_PADDING :: 2
SIDEBAR_WIDTH :: SIDEBAR_PORTRAIT_WIDTH + 2 * SIDEBAR_PADDING

TOPBAR_HEIGHT :: 32

SDL_AppIterate :: proc "cdecl" (appstate : rawptr) -> sdl3.AppResult {
	context = runtime.default_context()

	statistics_sw := get_time()

	// Process window changes.
	if !game.window_size_valid {
		w, h : c.int
		assert(sdl3.GetWindowSizeInPixels(game.window, &w, &h))
		game.window_size = { w, h }
		// Resize the viewport.
		game.canvas_render_size = { w - SIDEBAR_WIDTH, h - TOPBAR_HEIGHT }
		game.window_size_valid = true
		statistics_record_time(.window, &statistics_sw)
	}

	// Accumulate elapsed game time (RTC).
	now := get_time()
	elapsed_duration := get_duration(game.iterate_time, now)
	game.iterate_time = now
	game.dt_accumulator += elapsed_duration
	statistics_record_time(.timing, &statistics_sw)

	// Capture keyboard input state.
	num_keys : c.int
	keyboard_state := sdl3.GetKeyboardState(&num_keys)
	assert(keyboard_state != nil)
	game.keyboard = keyboard_state[:num_keys]
	statistics_record_time(.input, &statistics_sw)

	need_update_scores := false

	// Run main game logic (one loop per logical tick).
	for game.dt_accumulator >= game.time_per_logic_tick {

		// Run one logic tick.
		game.dt_accumulator -= game.time_per_logic_tick
		game.game_time += game.time_per_logic_tick

		remaining_game_duration := get_remaining_game_duration(&game)
		if remaining_game_duration <= 0 {
			continue
		}

		for _, i in game.entities {
			update_entity(&game.entities[i], &game)
		}

		for _, i in game.players {
			update_player(&game, i)
		}

		for i := 0; i < len(game.entities); {
			if game.entities[i].hp <= 0 {
				ordered_remove(&game.entities, i)
			} else {
				i += 1
			}
		}

		need_update_scores = true
	}

	statistics_record_time(.update_players, &statistics_sw)

	if need_update_scores {

		// Update coverage counters.
		// for &player in game.players {
		// 	player.coverage_score = 0
		// }
		// for i in 0 ..< game.canvas_size.x * game.canvas_size.y {
		// 	pixel := game.background[i]
		// 	determine_player_from_pixel :: proc(game : ^Game, pixel : [4]u8) -> int {
		// 		for config, i in game.player_configs {
		// 			if config.brush_color == pixel { return i }
		// 		}
		// 		return -1
		// 	}
		// 	player_index := determine_player_from_pixel(&game, pixel)
		// 	if player_index >= 0 {
		// 		game.players[player_index].coverage_score += 1
		// 	}
		// }

		// statistics_record_time(.update_coverage, &statistics_sw)

		// Update the background texture.
		sdl3.UpdateTexture(
			texture = game.background_texture,
			rect = &sdl3.Rect { 0, 0, game.canvas.size.x, game.canvas.size.y },
			pixels = raw_data(game.canvas.pixel_data),
			pitch = game.canvas.size.x * 4
		)
		statistics_record_time(.update_background, &statistics_sw)
	}

	// Render the main canvas.
	renderer := game.renderer

	sdl3.SetRenderDrawColor(renderer, 0, 0, 0, 0)
	sdl3.RenderClear(renderer)
	sdl3.RenderTexture(renderer, game.background_texture, &sdl3.FRect { 0, 0, cast(f32)game.canvas.size.x, cast(f32)game.canvas.size.y }, &sdl3.FRect { 0, TOPBAR_HEIGHT, cast(f32)game.canvas_render_size.x, cast(f32)game.canvas_render_size.y })
	statistics_record_time(.render_background, &statistics_sw)

	for _, i in game.entities {
		render_entity(&game.entities[i], &game)
	}
	for _, i in game.players {
		render_player(&game.players[i], &game.player_configs[i], &game)
	}
	statistics_record_time(.render_players, &statistics_sw)

	// GUI elements
	// Render the topbar.
	render_topbar(&game)
	// Render the sidebar.
	render_sidebar(&game)
	statistics_record_time(.render_gui, &statistics_sw)

	if get_remaining_game_duration(&game) <= 0 {
		// Game has finished. Display results.
		// Draw fullscreen semi transparent rect over the entire scene.
		sdl3.SetRenderDrawColor(renderer, 255, 255, 255, 127)
		sdl3.RenderFillRect(renderer, nil)
		render_result_window(&game)
		statistics_record_time(.render_result_window, &statistics_sw)
	}

	statistics_render(renderer)
	statistics_record_time(.render_statistics, &statistics_sw)

	sdl3.RenderPresent(renderer)
	statistics_record_time(.present, &statistics_sw)

	return .CONTINUE
}

statistics_record_time :: proc(id : Statistic, sw : ^SDL_Time) {
	now := get_time()
	ms := get_duration_ms32(sw^, now)
	sw^ = now
	statistics_record(id, ms)
}

statistics_render :: proc(renderer : ^sdl3.Renderer) {
	sdl3.SetRenderDrawColor(renderer, 0, 0, 0, 255)
	for i in 0 ..< len(statistics) {
		name := statistics[i].name
		avg := statistics[i].sum_in_queue / cast(f32)queue.len(statistics[i].queue)
		max := statistics[i].max
		buf : [200]u8
		fmt.bprintf(buf[:], "%30v: Avg %.2f - Max %.2f", name, avg, max)
		sdl3.RenderDebugText(renderer, 0, cast(f32)(i * 10), auto_cast raw_data(buf[:]))
	}
}

SDL_AppEvent :: proc "cdecl" (appstate : rawptr, event : ^sdl3.Event) -> sdl3.AppResult {
	context = runtime.default_context()
	sw := get_time()
	#partial switch event.type {
	case .QUIT:
		return .SUCCESS
	case .KEY_DOWN:
		if event.key.scancode == .ESCAPE {
			return .SUCCESS
		} else if event.key.scancode == .RETURN {
			duration := get_remaining_game_duration(&game)
			if duration <= 0 {
				game_new(&game)
			}
		}
	case .WINDOW_RESIZED:
		game.window_size_valid = false
	}
	statistics_record_time(.event, &sw)
	return .CONTINUE
}

SDL_AppQuit :: proc "cdecl" (appstate : rawptr, result : sdl3.AppResult) {
	context = runtime.default_context()

	delete(game.entities)
	sdl3.DestroyRenderer(game.renderer)
	sdl3.DestroyWindow(game.window)
}

main :: proc() {
	sdl3.RunApp(0, nil, SDL_AppMain, nil)
}

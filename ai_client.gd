extends Node
## Non-blocking HTTP bridge to the local OpenVINO City Intelligence Engine (127.0.0.1:8765).
## Never fabricates OpenVINO GPU acceleration or ML outputs when the AI service is offline.

const LOCAL_AI_URL := "http://127.0.0.1:8765"
const CityData = preload("res://scripts/city/city_data.gd")

func _base_url() -> String:
	if OS.has_feature("web"):
		var origin: Variant = JavaScriptBridge.eval("window.location.origin")
		if origin != null and str(origin) != "":
			return str(origin) + "/api"
	return LOCAL_AI_URL

signal ai_status_changed(status: Dictionary)
signal predictions_received(predictions: Dictionary, recommendations: Array)

var _http: HTTPRequest
var _in_flight: bool = false
var _pending_mode: String = "" # "health" or "predict"
var _warming_retried: bool = false

var service_online: bool = false
var selected_device: String = "OFFLINE"
var available_devices: Array = []
var gpu_available: bool = false
var gpu_note: String = "Checking OpenVINO service..."
var model_name: String = "CityFloodRisk-ONNX (Not connected)"
var last_inference_ms: float = 0.0
var prediction_count: int = 0
var last_error: String = ""

func _ready() -> void:
	_http = HTTPRequest.new()
	_http.timeout = 8.0
	add_child(_http)
	_http.request_completed.connect(_on_request_completed)
	check_health()

func check_health() -> void:
	if _in_flight:
		return
	_in_flight = true
	_pending_mode = "health"
	var err := _http.request(_base_url() + "/health")
	if err != OK:
		_in_flight = false
		_mark_offline("HTTP request init failed (code %d)." % err)

func request_city_analysis() -> void:
	if _in_flight:
		return
	var district_payload: Array = []
	var eval_rain := maxf(GameState.rainfall_mm_hr, GameState.forecast_next_6h_mm)
	for d in GameState.districts:
		district_payload.append({
			"district_id": d["id"],
			"district_name": d["name"],
			"rainfall_intensity": eval_rain,
			"rainfall_duration": float(maxi(2, 6 if GameState.stage == "PREP" else 10)),
			"drainage_capacity": float(d["drainage_capacity"]) * (1.0 - 0.65 * float(d["drain_blockage"])),
			"elevation": float(d["elevation_m"]),
			"surface_imperviousness": float(d["imperviousness"]),
			"distance_to_channel": float(d["distance_to_channel_m"]),
			"population_density": float(d["population_density"]),
			"water_accumulation": float(d["water_level_m"]),
			"infra_condition": float(d["infra_condition"]),
			"waste_backlog": float(d["waste_backlog"]),
			"road_resilience": float(d["road_resilience"]),
			"emergency_readiness": float(d["emergency_readiness"])
		})

	var body := JSON.stringify({
		"budget_cr": GameState.budget_cr,
		"hours_to_peak": maxi(1, CityData.MONSOON_START_HOUR - GameState.current_hour),
		"stage": GameState.stage,
		"districts": district_payload
	})

	_in_flight = true
	_pending_mode = "predict"
	var headers := ["Content-Type: application/json"]
	var err := _http.request(_base_url() + "/predict", headers, HTTPClient.METHOD_POST, body)
	if err != OK:
		_in_flight = false
		_mark_offline("Failed to reach OpenVINO service.")
		_apply_deterministic_offline_fallback()

func _on_request_completed(result: int, response_code: int, _headers: PackedStringArray, body: PackedByteArray) -> void:
	var mode := _pending_mode
	_in_flight = false
	_pending_mode = ""

	if result != HTTPRequest.RESULT_SUCCESS or response_code != 200:
		_mark_offline("AI Service offline (HTTP %d, result %d). Using transparent deterministic heuristic." % [response_code, result])
		if mode == "predict":
			_apply_deterministic_offline_fallback()
		return

	var parsed: Variant = JSON.parse_string(body.get_string_from_utf8())
	if typeof(parsed) != TYPE_DICTIONARY:
		_mark_offline("Invalid JSON response from AI Service.")
		_apply_deterministic_offline_fallback()
		return
	var data: Dictionary = parsed

	if mode == "health":
		var status_str := str(data.get("status", ""))
		var loaded := bool(data.get("model_loaded", false))
		var is_warming := (status_str == "warming")
		if not loaded and not is_warming:
			_mark_offline(str(data.get("error", "OpenVINO model not loaded.")))
			return

		service_online = true
		selected_device = str(data.get("selected_device", "WARMING" if is_warming else "CPU"))
		available_devices = data.get("available_devices", [])
		gpu_available = bool(data.get("gpu_available", false))
		gpu_note = str(data.get("device_diagnostic", ""))
		model_name = str(data.get("model_name", "OpenVINO ONNX Model"))
		last_inference_ms = float(data.get("last_inference_ms", last_inference_ms))
		last_error = str(data.get("error", ""))
		_notify_web_offline(false, "")
		ai_status_changed.emit(get_telemetry_dict())

		if is_warming:
			if not _warming_retried:
				_warming_retried = true
				get_tree().create_timer(1.5).timeout.connect(func():
					if is_inside_tree() and not _in_flight and selected_device == "WARMING":
						check_health()
				, CONNECT_ONE_SHOT)
		else:
			_warming_retried = false

		if not is_warming or GameState.ai_predictions.is_empty():
			request_city_analysis()
	elif mode == "predict":
		service_online = true
		_warming_retried = false
		selected_device = str(data.get("selected_device", selected_device))
		last_inference_ms = float(data.get("inference_ms", 0.0))
		prediction_count = int(data.get("prediction_count", prediction_count + 1))
		model_name = str(data.get("model_name", model_name))
		gpu_available = bool(data.get("gpu_available", gpu_available))
		gpu_note = str(data.get("device_diagnostic", gpu_note))
		last_error = ""

		var preds: Dictionary = {}
		for item in data.get("predictions", []):
			preds[item["district_id"]] = item
		var recs: Array[Dictionary] = []
		for r in data.get("recommendations", []):
			recs.append(r)

		GameState.ai_predictions = preds
		GameState.ai_recommendations = recs
		_notify_web_offline(false, "")
		_notify_web_prediction()
		ai_status_changed.emit(get_telemetry_dict())
		predictions_received.emit(preds, recs)

func _mark_offline(msg: String) -> void:
	service_online = false
	selected_device = "OFFLINE (Heuristic Fallback)"
	gpu_available = false
	last_error = msg
	_notify_web_offline(true, msg)
	ai_status_changed.emit(get_telemetry_dict())

func _notify_web_offline(is_offline: bool, reason: String = "") -> void:
	if OS.has_feature("web"):
		JavaScriptBridge.eval("window.citypulseSetOffline && window.citypulseSetOffline(%s, %s)" % [
			"true" if is_offline else "false",
			JSON.stringify(reason)
		])

func _notify_web_prediction() -> void:
	if OS.has_feature("web"):
		JavaScriptBridge.eval("window.citypulseOnPrediction && window.citypulseOnPrediction(%s, %s)" % [
			JSON.stringify(selected_device),
			str(last_inference_ms)
		])

func _apply_deterministic_offline_fallback() -> void:
	_notify_web_offline(true, last_error)
	# Explicit non-AI deterministic fallback when local OpenVINO service is unreachable
	var preds: Dictionary = {}
	var recs: Array[Dictionary] = []
	var eval_rain := maxf(GameState.rainfall_mm_hr, GameState.forecast_next_6h_mm)
	for d in GameState.districts:
		var eff_drain := float(d["drainage_capacity"]) * (1.0 - 0.65 * float(d["drain_blockage"]))
		var raw := (eval_rain / 95.0) * 55.0 + (1.0 - eff_drain) * 32.0 + (1.0 / maxf(1.2, float(d["elevation_m"]))) * 22.0 + float(d["water_level_m"]) * 28.0
		var score := clampf(raw, 4.0, 99.0)
		var cat := "LOW"
		if score >= 75.0:
			cat = "CRITICAL"
		elif score >= 52.0:
			cat = "HIGH"
		elif score >= 30.0:
			cat = "MODERATE"
		preds[d["id"]] = {
			"district_id": d["id"],
			"risk_score": score,
			"risk_category": cat,
			"confidence_margin": null,
			"source": "Deterministic Fallback (AI Offline)",
			"top_factors": ["Drainage deficit", "Low elevation", "Forecast rainfall"],
			"explanation": "%s shows elevated hydraulic exposure (fallback formula; start local OpenVINO service for ML inference)." % d["name"]
		}
		if score >= 52.0 and GameState.budget_cr >= 10.0:
			var iid := "waste_clearance" if float(d["waste_backlog"]) > 0.60 else "upgrade_drainage"
			var spec: Dictionary = CityData.INTERVENTIONS[iid]
			if GameState.budget_cr >= float(spec["cost"]):
				recs.append({
					"district_id": d["id"],
					"district_name": d["name"],
					"intervention_id": iid,
					"intervention_name": spec["short_name"],
					"cost_cr": spec["cost"],
					"expected_risk_drop": 18.0,
					"urgency": cat,
					"planner_type": "Rule-Based Fallback",
					"reason": "Offline heuristic recommends %s in %s." % [spec["short_name"], d["name"]]
				})
	GameState.ai_predictions = preds
	GameState.ai_recommendations = recs
	predictions_received.emit(preds, recs)

func get_telemetry_dict() -> Dictionary:
	return {
		"online": service_online,
		"device": selected_device,
		"available_devices": available_devices,
		"gpu_available": gpu_available,
		"gpu_note": gpu_note,
		"model_name": model_name,
		"inference_ms": last_inference_ms,
		"prediction_count": prediction_count,
		"error": last_error
	}

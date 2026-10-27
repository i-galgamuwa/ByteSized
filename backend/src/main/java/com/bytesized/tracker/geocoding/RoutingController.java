package com.bytesized.tracker.geocoding;

import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

import tools.jackson.databind.JsonNode;
import tools.jackson.databind.ObjectMapper;

@RestController
@RequestMapping("/api/v1/routing")
public class RoutingController {

    private static final Logger log = LoggerFactory.getLogger(RoutingController.class);
    private final HttpClient http;
    private final ObjectMapper objectMapper;

    public RoutingController(ObjectMapper objectMapper) {
        this.http = HttpClient.newBuilder()
                .connectTimeout(Duration.ofSeconds(5))
                .followRedirects(HttpClient.Redirect.NORMAL)
                .build();
        this.objectMapper = objectMapper;
    }

    public record RouteResponse(List<List<Double>> coordinates, double distanceMeters, double durationSeconds) {}

    @GetMapping("/directions")
    public RouteResponse directions(
            @RequestParam double startLat,
            @RequestParam double startLng,
            @RequestParam double endLat,
            @RequestParam double endLng) {
        try {
            String url = String.format(java.util.Locale.US,
                    "https://router.project-osrm.org/route/v1/driving/%.6f,%.6f;%.6f,%.6f?overview=full&geometries=geojson",
                    startLng, startLat, endLng, endLat);
            
            HttpRequest request = HttpRequest.newBuilder()
                    .uri(URI.create(url))
                    .header("User-Agent", "ByteSizedTracker/1.0")
                    .header("Accept", "application/json")
                    .timeout(Duration.ofSeconds(6))
                    .GET()
                    .build();

            HttpResponse<String> response = http.send(request, HttpResponse.BodyHandlers.ofString());

            if (response.statusCode() == 200 && response.body() != null) {
                JsonNode root = objectMapper.readTree(response.body());
                JsonNode routes = root.path("routes");
                if (routes.isArray() && !routes.isEmpty()) {
                    JsonNode firstRoute = routes.get(0);
                    JsonNode coordsNode = firstRoute.path("geometry").path("coordinates");
                    List<List<Double>> coords = new ArrayList<>();
                    if (coordsNode.isArray()) {
                        for (JsonNode pt : coordsNode) {
                            if (pt.isArray() && pt.size() >= 2) {
                                coords.add(List.of(pt.get(0).asDouble(), pt.get(1).asDouble()));
                            }
                        }
                    }
                    double distance = firstRoute.path("distance").asDouble(0.0);
                    double duration = firstRoute.path("duration").asDouble(0.0);
                    log.info("Calculated route between ({}, {}) and ({}, {}): {} points, {}m",
                            startLat, startLng, endLat, endLng, coords.size(), (int) distance);
                    return new RouteResponse(coords, distance, duration);
                }
            } else {
                log.warn("OSRM returned status {}: {}", response.statusCode(), response.body());
            }
        } catch (Exception e) {
            log.warn("OSRM routing failed for ({}, {}) to ({}, {}): {}", startLat, startLng, endLat, endLng, e.getMessage());
        }
        return new RouteResponse(Collections.emptyList(), 0, 0);
    }
}

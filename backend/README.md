# ByteSized GPS Sales & Marketing Tracking System

Java (Spring Boot 4, Java 21) backend with live GPS tracking for field agents, geofenced visit
verification, and live location updates for the web dashboard (OpenStreetMap / Leaflet on the frontend).

## Run

Requirements: Java 21. Maven, a database and Docker are **not** needed (Maven wrapper + embedded H2).

```bash
cd backend
./mvnw spring-boot:run        # Windows: mvnw.cmd spring-boot:run
```

The API is served at http://localhost:8080/api/v1. Demo data is created on first start (stored in `backend/data/`,
delete that folder to reset).

| Username | Password | Role |
|---|---|---|
| manager | manager123 | MANAGER (dashboard) |
| rep1, rep2, rep3 | rep123 | REP (agent app simulator) |
| admin | admin123 | ADMIN |

**Demo pages:** local-only test pages (`src/main/resources/static/`: login, manager dashboard, agent simulator)
are gitignored and not part of this repository. Without them, test the API with curl/Postman using the endpoints below.

H2 console: http://localhost:8080/h2-console (JDBC URL `jdbc:h2:file:./data/tracker`, user `sa`, no password).

### PostgreSQL instead of H2

```bash
./mvnw spring-boot:run -Dspring-boot.run.profiles=postgres
```
with `DB_URL`, `DB_USER`, `DB_PASSWORD` environment variables. Set `JWT_SECRET` (32+ chars) for any real deployment.

## How it works

```
Agent phone ──POST /locations/batch──▶ Spring Boot ──save──▶ DB
                                          │
                                          └──WebSocket /topic/locations──▶ Manager dashboard (Leaflet + OSM)
```

- **Shifts are the privacy boundary.** Locations are rejected unless the agent has an open shift; the
  dashboard only shows positions from the current shift. Raw GPS points are deleted after 90 days (`RetentionJob`).
- **Ping validation:** drops fixes with accuracy worse than 100 m, future timestamps, and impossible jumps (> 250 km/h).
- **Visit verification:** a visit is `VERIFIED` when both the start and end positions are inside the client's
  geofence radius (allowing up to 30 m of GPS error), otherwise `UNVERIFIED`.
- **Live status:** `ACTIVE`, `ON_VISIT`, `STALE` (no fix for 5 min), `OFF_SHIFT`.
- **Geocoding:** OpenStreetMap Nominatim, limited to Sri Lanka, throttled to 1 request/s. Address coverage in
  Sri Lanka is limited, so clients can also be placed by dropping a pin on the map.

All thresholds are in `src/main/resources/application.properties` (`app.tracking.*`).

## API (`/api/v1`, JSON, `Authorization: Bearer <token>`)

| Method & path | Role | Purpose |
|---|---|---|
| `POST /auth/login` | – | `{username, password}` → `{token, user}` |
| `GET /users/me` | any | Current user |
| `GET /users?role=REP` | MANAGER | List agents |
| `POST /users` | ADMIN | Create user |
| `POST /shifts/start`, `POST /shifts/end`, `GET /shifts/current` | REP | Shift on/off |
| `POST /locations/batch` | REP | `{pings:[{lat,lng,accuracyM,speedMps,battery,recordedAt}]}` |
| `POST /visits/start` | REP | `{clientId, lat, lng, accuracyM}` |
| `POST /visits/{id}/end` | REP | `{lat, lng, accuracyM, notes}` |
| `GET /visits/current`, `GET /visits/mine?date=` | REP | Agent's visits |
| `GET /visits?from=&to=&repId=&status=` | MANAGER | Visit log |
| `GET /clients`, `GET /clients/nearby?lat=&lng=` | any | Clients |
| `POST /clients`, `PUT /clients/{id}`, `DELETE /clients/{id}` | MANAGER | `{name, address, lat, lng, radiusM}` (address is geocoded if lat/lng omitted) |
| `GET /geocode/search?q=` | any | Address search (Nominatim) |
| `GET /tracking/live` | MANAGER | Snapshot of agents on shift |
| `GET /tracking/reps/{id}/route?date=` | MANAGER | Day's GPS path, distance, visits |
| `GET /reports/summary?from=&to=` | MANAGER | Per-agent visits, verified %, avg duration, km, shift hours |
| `GET /reports/visits.csv?from=&to=` | MANAGER | Visit log CSV |

**WebSocket (STOMP):** connect to `ws://host:8080/ws` with STOMP header `Authorization: Bearer <token>`
(manager/admin only), subscribe to `/topic/locations` and `/topic/visits`.

## Building the Android (Java) app against this API

- Run tracking in a **foreground service** (persistent notification) using `FusedLocationProviderClient`
  with an interval of 15–30 s; request `ACCESS_FINE_LOCATION` and `ACCESS_BACKGROUND_LOCATION`.
- Buffer fixes in a local Room/SQLite table and upload with `POST /locations/batch`; on network errors keep
  them and retry. On HTTP 409 (no shift) stop tracking.
- Upload the buffer before calling `/visits/start` or `/visits/{id}/end`, so fixes arrive in time order.
- Show the map with **osmdroid** (OpenStreetMap), no API key needed.

## Project layout

```
src/main/java/com/bytesized/tracker/
  auth/ user/ client/ shift/ location/ visit/ report/ geocoding/ config/ common/
src/main/resources/application*.properties
```

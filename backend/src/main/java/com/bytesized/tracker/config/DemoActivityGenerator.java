package com.bytesized.tracker.config;

import java.time.Instant;
import java.time.LocalDate;
import java.time.LocalTime;
import java.time.ZoneId;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Random;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.stereotype.Component;
import org.springframework.transaction.annotation.Transactional;

import com.bytesized.tracker.assignment.Assignment;
import com.bytesized.tracker.assignment.AssignmentPriority;
import com.bytesized.tracker.assignment.AssignmentRepository;
import com.bytesized.tracker.client.Client;
import com.bytesized.tracker.client.ClientRepository;
import com.bytesized.tracker.common.GeoUtils;
import com.bytesized.tracker.location.LocationPing;
import com.bytesized.tracker.location.LocationPingRepository;
import com.bytesized.tracker.shift.Shift;
import com.bytesized.tracker.shift.ShiftRepository;
import com.bytesized.tracker.user.Role;
import com.bytesized.tracker.user.User;
import com.bytesized.tracker.user.UserRepository;
import com.bytesized.tracker.visit.Visit;
import com.bytesized.tracker.visit.VisitRepository;
import com.bytesized.tracker.visit.VisitStatus;

/**
 * Generates a plausible history of field work so reporting and live screens have real data to show.
 * Also seeds planned assignments and smooth road-following route replays for team demonstrations.
 */
@Component
public class DemoActivityGenerator {

    private static final Logger log = LoggerFactory.getLogger(DemoActivityGenerator.class);

    private static final long SEED = 20261001L;
    private static final int PING_INTERVAL_MIN = 5;
    private static final double ACCURACY_TOLERANCE_M = 30;
    /** Roughly 25 km/h through Colombo traffic. */
    private static final double TRAVEL_SPEED_MPS = 7.0;

    // Key Colombo road junctions for road-following route replay trajectories
    private static final double[] HUB_FORT = { 6.9335, 79.8500 };
    private static final double[] HUB_MARADANA = { 6.9280, 79.8660 };
    private static final double[] HUB_BORELLA = { 6.9145, 79.8785 };
    private static final double[] HUB_RAJAGIRIYA = { 6.9090, 79.8945 };
    private static final double[] HUB_HORTON = { 6.9115, 79.8710 };
    private static final double[] HUB_KOLLUPITIYA = { 6.9110, 79.8505 };
    private static final double[] HUB_BAMBALAPITIYA = { 6.8935, 79.8555 };
    private static final double[] HUB_WELLAWATTE = { 6.8750, 79.8600 };
    private static final double[] HUB_DEHIWALA = { 6.8510, 79.8650 };
    private static final double[] HUB_KOHUWALA = { 6.8570, 79.8820 };
    private static final double[] HUB_NUGEGODA = { 6.8650, 79.8995 };

    private static final String[] NOTES = {
            "Stock levels checked, reorder placed.",
            "Discussed new product line, follow-up next week.",
            "Collected payment for last invoice.",
            "Owner unavailable, spoke with the manager.",
            "Shelf display refreshed.",
            "Price list updated for the new quarter.",
            "Return pickup arranged for damaged units."
    };
    private static final String[] OFFSITE_NOTES = {
            "Met the owner at a nearby office.",
            "Shop closed, met the manager down the road.",
            "Handover done at the warehouse instead."
    };

    private final UserRepository users;
    private final ClientRepository clients;
    private final ShiftRepository shifts;
    private final VisitRepository visits;
    private final LocationPingRepository pings;
    private final AssignmentRepository assignments;

    public DemoActivityGenerator(UserRepository users, ClientRepository clients, ShiftRepository shifts,
            VisitRepository visits, LocationPingRepository pings, AssignmentRepository assignments) {
        this.users = users;
        this.clients = clients;
        this.shifts = shifts;
        this.visits = visits;
        this.pings = pings;
        this.assignments = assignments;
    }

    private record DemoStop(Client client, String notes, int durationMin, List<double[]> pathWaypoints, Assignment assignment) {}

    @Transactional
    public void generate(int days, ZoneId zone) {
        List<User> reps = users.findByRoleOrderByFullName(Role.REP);
        List<Client> allClients = clients.findByActiveTrueOrderByName();
        if (reps.isEmpty() || allClients.isEmpty()) {
            return;
        }

        Random random = new Random(SEED);
        LocalDate today = LocalDate.now(zone);
        int visitCount = 0;

        // Past days are complete: shift opened, work done, shift closed.
        for (int ago = days; ago >= 1; ago--) {
            LocalDate day = today.minusDays(ago);
            // Sunday is a rest day, giving weekly charts a realistic shape.
            if (day.getDayOfWeek().getValue() == 7) {
                continue;
            }
            for (User rep : reps) {
                visitCount += workDay(rep, allClients, day, zone, random, false);
            }
        }

        log.info("Seeded demo activity: {} visits across {} days for {} agents", visitCount, days, reps.size());
    }

    /**
     * Ensures realistic visit assignments for today/tomorrow and completed demo routes for Route Replay.
     * Always relative to today, so demonstrations work consistently regardless of when executed.
     */
    @Transactional
    public void ensureDemoPlansAndReplays(ZoneId zone) {
        LocalDate today = LocalDate.now(zone);
        LocalDate tomorrow = today.plusDays(1);
        LocalDate yesterday = today.minusDays(1);

        User manager = users.findByUsername("manager").orElse(null);
        User rep1 = users.findByUsername("rep1").orElse(null); // Kasun Silva
        User rep2 = users.findByUsername("rep2").orElse(null); // Tharindu Fernando
        User rep3 = users.findByUsername("rep3").orElse(null); // Dilini Jayawardena

        if (manager == null || rep1 == null || rep2 == null || rep3 == null) {
            return;
        }

        List<Client> allClients = clients.findByActiveTrueOrderByName();
        if (allClients.size() < 6) {
            return;
        }

        Client ceylon = findClient(allClients, "Ceylon Traders");
        Client pharmacy = findClient(allClients, "City Pharmacy");
        Client greenMart = findClient(allClients, "Green Mart");
        Client islandMotors = findClient(allClients, "Island Motors");
        Client hardware = findClient(allClients, "Lanka Hardware");
        Client sunrise = findClient(allClients, "Sunrise Distributors");

        // 1. Seed demo plans (assignments) for today and tomorrow
        // Today
        Assignment a1_1 = seedAssignmentIfMissing(rep1, pharmacy, today, LocalTime.of(10, 0), AssignmentPriority.HIGH,
                "Urgent inventory replenishment check and invoice signature", manager);
        Assignment a1_2 = seedAssignmentIfMissing(rep1, ceylon, today, LocalTime.of(14, 0), AssignmentPriority.NORMAL,
                "Follow up on bulk order fulfillment and collect customer feedback", manager);

        Assignment a2_1 = seedAssignmentIfMissing(rep2, greenMart, today, LocalTime.of(11, 0), AssignmentPriority.NORMAL,
                "Present organic produce pricing proposal and review shelf placement", manager);
        Assignment a2_2 = seedAssignmentIfMissing(rep2, sunrise, today, LocalTime.of(15, 30), AssignmentPriority.HIGH,
                "Resolve delayed shipment complaint with branch manager", manager);

        Assignment a3_1 = seedAssignmentIfMissing(rep3, hardware, today, LocalTime.of(10, 30), AssignmentPriority.HIGH,
                "Key account bi-weekly review and payment collection", manager);
        Assignment a3_2 = seedAssignmentIfMissing(rep3, islandMotors, today, LocalTime.of(14, 30), AssignmentPriority.NORMAL,
                "Verify maintenance supplies inventory and schedule next delivery", manager);

        // Tomorrow
        seedAssignmentIfMissing(rep1, hardware, tomorrow, LocalTime.of(9, 30), AssignmentPriority.HIGH,
                "Review new catalog items and discuss credit limit extension", manager);
        seedAssignmentIfMissing(rep1, islandMotors, tomorrow, LocalTime.of(13, 30), AssignmentPriority.NORMAL,
                "Routine site visit and spare parts delivery inspection", manager);

        seedAssignmentIfMissing(rep2, pharmacy, tomorrow, LocalTime.of(10, 30), AssignmentPriority.NORMAL,
                "Deliver seasonal promotional banners and product samples", manager);
        seedAssignmentIfMissing(rep2, ceylon, tomorrow, LocalTime.of(14, 30), AssignmentPriority.HIGH,
                "Contract renewal discussion with procurement head", manager);

        seedAssignmentIfMissing(rep3, greenMart, tomorrow, LocalTime.of(9, 0), AssignmentPriority.HIGH,
                "Stock intake verification for cold storage section", manager);
        seedAssignmentIfMissing(rep3, sunrise, tomorrow, LocalTime.of(13, 0), AssignmentPriority.NORMAL,
                "Regular monthly account audit and relationship meeting", manager);

        // 2. Tharindu Fernando (rep2) and Kasun Silva (rep1) are live field reps (non-placeholder).
        // Clean up any previously generated demo route, pings, or demo visits for rep2 for today:
        cleanSimulatedReplayToday(rep2, today, zone, a2_1);

        // Seed realistic demo route replay ONLY for Dilini Jayawardena (rep3) for today
        ensureRepReplay(rep3, today, zone, 9, 0, HUB_NUGEGODA, List.of(
                new DemoStop(sunrise, "Verified warehouse stock intake and reviewed batch expiry dates.", 35,
                        List.of(HUB_NUGEGODA), null),
                new DemoStop(islandMotors, "Checked lubricants and filters inventory; collected quarterly order forecast.", 40,
                        List.of(HUB_KOHUWALA, HUB_DEHIWALA), a3_2),
                new DemoStop(hardware, "Key account bi-weekly review and payment collection completed with store owner.", 45,
                        List.of(HUB_WELLAWATTE, HUB_BAMBALAPITIYA, HUB_KOLLUPITIYA, HUB_FORT), a3_1)
        ), List.of(HUB_MARADANA, HUB_HORTON));

        // 3. Ensure yesterday has a completed replay for all 3 agents
        ensureRepReplay(rep1, yesterday, zone, 8, 45, HUB_BAMBALAPITIYA, List.of(
                new DemoStop(pharmacy, "Discussed emergency medicine supply chain and recorded reorder requirements.", 35,
                        List.of(HUB_KOLLUPITIYA), null),
                new DemoStop(hardware, "Met procurement team for plumbing fittings catalog review.", 40,
                        List.of(HUB_FORT), null),
                new DemoStop(greenMart, "Routine display audit and payment collection for previous delivery.", 35,
                        List.of(HUB_MARADANA, HUB_BORELLA, HUB_RAJAGIRIYA), null)
        ), List.of(HUB_HORTON, HUB_BAMBALAPITIYA));

        ensureRepReplay(rep2, yesterday, zone, 8, 30, HUB_FORT, List.of(
                new DemoStop(hardware, "Reviewed stock turnover and addressed delayed shipment query.", 35,
                        List.of(HUB_FORT), null),
                new DemoStop(ceylon, "Signed consignment extension agreement for upcoming holiday season.", 40,
                        List.of(HUB_KOLLUPITIYA, HUB_BAMBALAPITIYA), null),
                new DemoStop(islandMotors, "Confirmed spare parts batch delivery schedule for next week.", 35,
                        List.of(HUB_WELLAWATTE, HUB_DEHIWALA), null)
        ), List.of(HUB_KOHUWALA, HUB_NUGEGODA));

        ensureRepReplay(rep3, yesterday, zone, 9, 15, HUB_NUGEGODA, List.of(
                new DemoStop(greenMart, "Processed return of damaged goods and issued credit note.", 30,
                        List.of(HUB_BORELLA, HUB_RAJAGIRIYA), null),
                new DemoStop(pharmacy, "Conducted product knowledge briefing with pharmacy counter staff.", 45,
                        List.of(HUB_HORTON, HUB_KOLLUPITIYA), null),
                new DemoStop(sunrise, "Finalized monthly distributor sales target alignment.", 40,
                        List.of(HUB_BAMBALAPITIYA, HUB_KOHUWALA, HUB_NUGEGODA), null)
        ), List.of(HUB_DEHIWALA));

        log.info("Ensured demo assignments and route replays for today ({}), tomorrow ({}), and yesterday ({})",
                today, tomorrow, yesterday);
    }

    private void cleanSimulatedReplayToday(User rep, LocalDate date, ZoneId zone, Assignment assignment) {
        Instant dayStart = date.atStartOfDay(zone).toInstant();
        Instant dayEnd = date.plusDays(1).atStartOfDay(zone).toInstant();

        // 1. Reset today's assignment if it was tied to a demo visit
        if (assignment != null && assignment.getVisit() != null) {
            Visit v = assignment.getVisit();
            if (v.getStartAccuracyM() != null && Math.abs(v.getStartAccuracyM() - 8.0) < 0.001) {
                assignment.resetToPending();
                assignments.save(assignment);
            }
        }

        // 2. Remove demo visits generated for today (accuracy == 8.0)
        List<Visit> demoVisits = visits.search(rep.getId(), null, dayStart, dayEnd)
                .stream()
                .filter(v -> v.getStartAccuracyM() != null && Math.abs(v.getStartAccuracyM() - 8.0) < 0.001)
                .toList();
        if (!demoVisits.isEmpty()) {
            for (Visit v : demoVisits) {
                assignments.findExisting(rep.getId(), v.getClient().getId(), date).ifPresent(a -> {
                    if (v.equals(a.getVisit())) {
                        a.resetToPending();
                        assignments.save(a);
                    }
                });
            }
            visits.deleteAll(demoVisits);
        }

        // 3. Delete simulated pings for today (accuracy == 8.0)
        List<LocationPing> demoPings = pings.findByRepIdAndRecordedAtBetweenOrderByRecordedAtAsc(rep.getId(), dayStart, dayEnd)
                .stream()
                .filter(p -> p.getAccuracyM() != null && Math.abs(p.getAccuracyM() - 8.0) < 0.001)
                .toList();
        if (!demoPings.isEmpty()) {
            pings.deleteAll(demoPings);
        }
    }

    private void ensureRepReplay(User rep, LocalDate date, ZoneId zone, int startHour, int startMin,
            double[] startPoint, List<DemoStop> stops, List<double[]> returnWaypoints) {
        Instant dayStart = date.atStartOfDay(zone).toInstant();
        Instant dayEnd = date.plusDays(1).atStartOfDay(zone).toInstant();
        List<LocationPing> existingPings = pings.findByRepIdAndRecordedAtBetweenOrderByRecordedAtAsc(rep.getId(), dayStart, dayEnd);
        if (existingPings.size() >= 20) {
            return; // Route already populated
        }

        if (!existingPings.isEmpty()) {
            pings.deleteAll(existingPings);
        }

        // Close any dangling open shifts for this rep on this date
        shifts.findFirstByRepIdAndEndedAtIsNull(rep.getId()).ifPresent(s -> {
            s.setEndedAt(at(date, 13, 0, zone));
            shifts.save(s);
        });

        generateSmoothRoute(rep, date, zone, startHour, startMin, startPoint, stops, returnWaypoints);
    }

    private void generateSmoothRoute(User rep, LocalDate date, ZoneId zone, int startHour, int startMin,
            double[] startPoint, List<DemoStop> stops, List<double[]> returnWaypoints) {
        Instant clock = at(date, startHour, startMin, zone);
        Shift shift = shifts.save(new Shift(rep, clock));

        double[] currentPos = { startPoint[0], startPoint[1] };
        int battery = 94;

        // Starting fix
        savePing(rep, shift, currentPos[0], currentPos[1], 8.0, 0.0, battery, clock);

        for (DemoStop stop : stops) {
            Client client = stop.client;
            List<double[]> legPoints = new ArrayList<>(stop.pathWaypoints);
            legPoints.add(new double[] { client.getLatitude(), client.getLongitude() });

            for (double[] target : legPoints) {
                double distM = GeoUtils.distanceMeters(currentPos[0], currentPos[1], target[0], target[1]);
                if (distM > 20) {
                    int travelSec = Math.max(30, (int) Math.round(distM / TRAVEL_SPEED_MPS));
                    int steps = Math.max(1, travelSec / 30);
                    for (int s = 1; s <= steps; s++) {
                        double fraction = (double) s / steps;
                        double lat = currentPos[0] + (target[0] - currentPos[0]) * fraction;
                        double lng = currentPos[1] + (target[1] - currentPos[1]) * fraction;
                        clock = clock.plusSeconds(30L);
                        battery = Math.max(15, battery - (s % 5 == 0 ? 1 : 0));
                        savePing(rep, shift, lat, lng, 8.0, TRAVEL_SPEED_MPS, battery, clock);
                    }
                    currentPos = target;
                }
            }

            // Arrived at client - log visit
            double visitLat = client.getLatitude() + 0.0001;
            double visitLng = client.getLongitude() + 0.0001;
            double startDist = GeoUtils.distanceMeters(visitLat, visitLng, client.getLatitude(), client.getLongitude());

            Visit visit = visits.save(new Visit(rep, client, shift, clock, visitLat, visitLng, 8.0, startDist));
            savePing(rep, shift, visitLat, visitLng, 8.0, 0.0, battery, clock);

            for (int m = 5; m < stop.durationMin; m += 5) {
                savePing(rep, shift, visitLat, visitLng, 8.0, 0.0, battery, clock.plusSeconds(m * 60L));
            }

            clock = clock.plusSeconds(stop.durationMin * 60L);
            visit.end(clock, visitLat, visitLng, 8.0, startDist, VisitStatus.VERIFIED, stop.notes);
            visits.save(visit);
            savePing(rep, shift, visitLat, visitLng, 8.0, 0.0, battery, clock);

            if (stop.assignment != null) {
                stop.assignment.completeWith(visit);
                assignments.save(stop.assignment);
            }
            currentPos = new double[] { visitLat, visitLng };
        }

        if (returnWaypoints != null && !returnWaypoints.isEmpty()) {
            for (double[] target : returnWaypoints) {
                double distM = GeoUtils.distanceMeters(currentPos[0], currentPos[1], target[0], target[1]);
                if (distM > 20) {
                    int travelSec = Math.max(30, (int) Math.round(distM / TRAVEL_SPEED_MPS));
                    int steps = Math.max(1, travelSec / 30);
                    for (int s = 1; s <= steps; s++) {
                        double fraction = (double) s / steps;
                        double lat = currentPos[0] + (target[0] - currentPos[0]) * fraction;
                        double lng = currentPos[1] + (target[1] - currentPos[1]) * fraction;
                        clock = clock.plusSeconds(30L);
                        savePing(rep, shift, lat, lng, 8.0, TRAVEL_SPEED_MPS, battery, clock);
                    }
                    currentPos = target;
                }
            }
        }

        shift.setEndedAt(clock.plusSeconds(300L));
        shifts.save(shift);
    }

    private Client findClient(List<Client> list, String namePart) {
        return list.stream()
                .filter(c -> c.getName().toLowerCase().contains(namePart.toLowerCase()))
                .findFirst()
                .orElse(null);
    }

    private Assignment seedAssignmentIfMissing(User rep, Client client, LocalDate date, LocalTime time,
            AssignmentPriority priority, String note, User createdBy) {
        if (rep == null || client == null) return null;
        return assignments.findExisting(rep.getId(), client.getId(), date)
                .orElseGet(() -> assignments.save(new Assignment(rep, client, date, time, priority, note, createdBy)));
    }

    /** @return number of visits created. */
    private int workDay(User rep, List<Client> allClients, LocalDate day, ZoneId zone, Random random,
            boolean inProgressDay) {

        Instant shiftStart = at(day, 8, 15 + random.nextInt(30), zone);
        Shift shift = shifts.save(new Shift(rep, shiftStart));

        List<Client> route = new ArrayList<>(allClients);
        Collections.shuffle(route, random);
        int stops = inProgressDay ? 2 + random.nextInt(2) : 3 + random.nextInt(3);
        route = route.subList(0, Math.min(stops, route.size()));

        Instant clock = shiftStart;
        double[] position = { route.get(0).getLatitude(), route.get(0).getLongitude() };
        int battery = 85 + random.nextInt(15);
        int created = 0;

        for (int i = 0; i < route.size(); i++) {
            Client client = route.get(i);

            double metres = GeoUtils.distanceMeters(position[0], position[1],
                    client.getLatitude(), client.getLongitude());
            int travelMin = Math.max(8, (int) Math.round(metres / TRAVEL_SPEED_MPS / 60));
            for (int m = PING_INTERVAL_MIN; m <= travelMin; m += PING_INTERVAL_MIN) {
                double f = (double) m / travelMin;
                savePing(rep, shift,
                        position[0] + (client.getLatitude() - position[0]) * f,
                        position[1] + (client.getLongitude() - position[1]) * f,
                        8 + random.nextInt(12), TRAVEL_SPEED_MPS, battery,
                        clock.plusSeconds(m * 60L));
            }
            clock = clock.plusSeconds(travelMin * 60L);
            battery = Math.max(12, battery - random.nextInt(3));

            boolean offsite = random.nextInt(6) == 0;
            double accuracy = 6 + random.nextInt(14);
            double[] fix = offsite
                    ? offset(client, client.getRadiusM() + 250 + random.nextInt(400), random)
                    : offset(client, client.getRadiusM() * 0.5 * random.nextDouble(), random);

            double startDistance = GeoUtils.distanceMeters(fix[0], fix[1],
                    client.getLatitude(), client.getLongitude());
            Visit visit = visits.save(new Visit(rep, client, shift, clock, fix[0], fix[1], accuracy, startDistance));
            created++;
            savePing(rep, shift, fix[0], fix[1], accuracy, 0.0, battery, clock);

            int durationMin = 15 + random.nextInt(40);

            if (inProgressDay && i == route.size() - 1) {
                position = fix;
                clock = clock.plusSeconds(durationMin * 60L);
                break;
            }

            Instant endedAt = clock.plusSeconds(durationMin * 60L);
            double endAccuracy = 6 + random.nextInt(14);
            double[] endFix = offset(client, offsite
                    ? client.getRadiusM() + 200 + random.nextInt(300)
                    : client.getRadiusM() * 0.5 * random.nextDouble(), random);
            double endDistance = GeoUtils.distanceMeters(endFix[0], endFix[1],
                    client.getLatitude(), client.getLongitude());

            boolean verified = inside(startDistance, accuracy, client.getRadiusM())
                    && inside(endDistance, endAccuracy, client.getRadiusM());

            visit.end(endedAt, endFix[0], endFix[1], endAccuracy, endDistance,
                    verified ? VisitStatus.VERIFIED : VisitStatus.UNVERIFIED,
                    pick(verified ? NOTES : OFFSITE_NOTES, random));
            savePing(rep, shift, endFix[0], endFix[1], endAccuracy, 0.0, battery, endedAt);

            clock = endedAt;
            position = endFix;
        }

        if (!inProgressDay) {
            shift.setEndedAt(clock.plusSeconds((20 + random.nextInt(40)) * 60L));
        }
        return created;
    }

    private static boolean inside(double distanceM, double accuracyM, int radiusM) {
        return distanceM - Math.min(accuracyM, ACCURACY_TOLERANCE_M) <= radiusM;
    }

    private static double[] offset(Client c, double metres, Random random) {
        double bearing = random.nextDouble() * 2 * Math.PI;
        double dLat = metres * Math.cos(bearing) / 111_320.0;
        double dLng = metres * Math.sin(bearing)
                / (111_320.0 * Math.cos(Math.toRadians(c.getLatitude())));
        return new double[] { c.getLatitude() + dLat, c.getLongitude() + dLng };
    }

    private void savePing(User rep, Shift shift, double lat, double lng, double accuracyM, Double speed,
            int battery, Instant at) {
        pings.save(new LocationPing(rep, shift, lat, lng, accuracyM, speed, battery, at, at));
    }

    private static Instant at(LocalDate day, int hour, int minute, ZoneId zone) {
        return day.atTime(LocalTime.of(hour, Math.min(minute, 59))).atZone(zone).toInstant();
    }

    private static String pick(String[] options, Random random) {
        return options[random.nextInt(options.length)];
    }
}

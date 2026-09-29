package com.bytesized.tracker.report;

import java.time.Duration;
import java.time.Instant;
import java.time.LocalDate;
import java.time.ZoneId;
import java.time.format.DateTimeFormatter;
import java.util.ArrayList;
import java.util.List;
import java.util.OptionalDouble;

import org.springframework.beans.factory.annotation.Value;
import org.springframework.format.annotation.DateTimeFormat;
import org.springframework.http.HttpHeaders;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.security.access.prepost.PreAuthorize;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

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

@RestController
@RequestMapping("/api/v1/reports")
@PreAuthorize("hasAnyRole('MANAGER','ADMIN')")
public class ReportController {

    private static final DateTimeFormatter CSV_TIME = DateTimeFormatter.ofPattern("yyyy-MM-dd HH:mm");

    private final UserRepository users;
    private final VisitRepository visits;
    private final LocationPingRepository pings;
    private final ShiftRepository shifts;
    private final ZoneId zone;

    public ReportController(UserRepository users, VisitRepository visits, LocationPingRepository pings,
            ShiftRepository shifts, @Value("${app.timezone}") String timezone) {
        this.users = users;
        this.visits = visits;
        this.pings = pings;
        this.shifts = shifts;
        this.zone = ZoneId.of(timezone);
    }

    public record RepSummary(
            Long repId,
            String repName,
            int visits,
            int verified,
            int unverified,
            int inProgress,
            Double verifiedPercent,
            Double avgVisitMin,
            double distanceKm,
            double shiftHours) {
    }

    public record Summary(LocalDate from, LocalDate to, List<RepSummary> reps) {
    }

    /** Per-rep metrics for the date range (inclusive, company timezone). Defaults to today. */
    @GetMapping("/summary")
    @Transactional(readOnly = true)
    public Summary summary(
            @RequestParam(required = false) @DateTimeFormat(iso = DateTimeFormat.ISO.DATE) LocalDate from,
            @RequestParam(required = false) @DateTimeFormat(iso = DateTimeFormat.ISO.DATE) LocalDate to) {
        LocalDate f = from != null ? from : LocalDate.now(zone);
        LocalDate t = to != null ? to : f;
        Instant start = f.atStartOfDay(zone).toInstant();
        Instant end = t.plusDays(1).atStartOfDay(zone).toInstant();

        List<RepSummary> rows = new ArrayList<>();
        for (User rep : users.findByRoleOrderByFullName(Role.REP)) {
            List<Visit> repVisits = visits.search(rep.getId(), null, start, end);
            int verified = count(repVisits, VisitStatus.VERIFIED);
            int unverified = count(repVisits, VisitStatus.UNVERIFIED);
            int completed = verified + unverified;
            OptionalDouble avg = repVisits.stream()
                    .filter(v -> v.getEndedAt() != null)
                    .mapToLong(v -> Duration.between(v.getStartedAt(), v.getEndedAt()).toMinutes())
                    .average();
            rows.add(new RepSummary(
                    rep.getId(),
                    rep.getFullName(),
                    repVisits.size(),
                    verified,
                    unverified,
                    count(repVisits, VisitStatus.IN_PROGRESS),
                    completed == 0 ? null : round1(100.0 * verified / completed),
                    avg.isPresent() ? round1(avg.getAsDouble()) : null,
                    round1(distanceKm(pings.findByRepIdAndRecordedAtBetweenOrderByRecordedAtAsc(rep.getId(), start, end))),
                    round1(shiftHours(shifts.findOverlapping(rep.getId(), start, end), start, end))));
        }
        return new Summary(f, t, rows);
    }

    /** Visit log as CSV for Excel. */
    @GetMapping(value = "/visits.csv", produces = "text/csv")
    @Transactional(readOnly = true)
    public ResponseEntity<String> visitsCsv(
            @RequestParam(required = false) @DateTimeFormat(iso = DateTimeFormat.ISO.DATE) LocalDate from,
            @RequestParam(required = false) @DateTimeFormat(iso = DateTimeFormat.ISO.DATE) LocalDate to) {
        LocalDate f = from != null ? from : LocalDate.now(zone);
        LocalDate t = to != null ? to : f;
        List<Visit> list = visits.search(null, null, f.atStartOfDay(zone).toInstant(),
                t.plusDays(1).atStartOfDay(zone).toInstant());

        StringBuilder csv = new StringBuilder(
                "Visit ID,Rep,Client,Started,Ended,Duration (min),Start distance (m),End distance (m),Status,Notes\n");
        for (Visit v : list) {
            csv.append(v.getId()).append(',')
                    .append(escape(v.getRep().getFullName())).append(',')
                    .append(escape(v.getClient().getName())).append(',')
                    .append(format(v.getStartedAt())).append(',')
                    .append(format(v.getEndedAt())).append(',')
                    .append(v.getEndedAt() == null ? "" : Duration.between(v.getStartedAt(), v.getEndedAt()).toMinutes()).append(',')
                    .append(Math.round(v.getStartDistanceM())).append(',')
                    .append(v.getEndDistanceM() == null ? "" : Math.round(v.getEndDistanceM())).append(',')
                    .append(v.getStatus()).append(',')
                    .append(escape(v.getNotes())).append('\n');
        }
        return ResponseEntity.ok()
                .header(HttpHeaders.CONTENT_DISPOSITION, "attachment; filename=\"visits-" + f + "-to-" + t + ".csv\"")
                .contentType(MediaType.parseMediaType("text/csv"))
                .body(csv.toString());
    }

    private static int count(List<Visit> list, VisitStatus status) {
        return (int) list.stream().filter(v -> v.getStatus() == status).count();
    }

    private static double distanceKm(List<LocationPing> list) {
        double metres = 0;
        for (int i = 1; i < list.size(); i++) {
            LocationPing a = list.get(i - 1);
            LocationPing b = list.get(i);
            metres += GeoUtils.distanceMeters(a.getLatitude(), a.getLongitude(), b.getLatitude(), b.getLongitude());
        }
        return metres / 1000;
    }

    private static double shiftHours(List<Shift> list, Instant from, Instant to) {
        long seconds = 0;
        for (Shift s : list) {
            Instant a = s.getStartedAt().isBefore(from) ? from : s.getStartedAt();
            Instant end = s.getEndedAt() == null ? Instant.now() : s.getEndedAt();
            Instant b = end.isAfter(to) ? to : end;
            if (b.isAfter(a)) {
                seconds += Duration.between(a, b).toSeconds();
            }
        }
        return seconds / 3600.0;
    }

    private static double round1(double v) {
        return Math.round(v * 10) / 10.0;
    }

    private String format(Instant instant) {
        return instant == null ? "" : CSV_TIME.format(instant.atZone(zone));
    }

    private static String escape(String s) {
        if (s == null) {
            return "";
        }
        // Quote, and neutralise leading formula characters so Excel does not execute them.
        String safe = s.matches("^[=+\\-@].*") ? "'" + s : s;
        return "\"" + safe.replace("\"", "\"\"") + "\"";
    }
}

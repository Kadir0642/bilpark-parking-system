package com.bilpark.backend.controller;

import com.bilpark.backend.service.RecordSummaryService;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

/** Open runaway debt for the admin panel. ADMIN only (SecurityConfig: /api/admin/**). */
@RestController
public class RunawayController {

    private final RecordSummaryService summaries;

    public RunawayController(RecordSummaryService summaries) {
        this.summaries = summaries;
    }

    // GET /api/admin/runaways/open?page=0&size=50 — total and count over all records, newest exit first
    @GetMapping("/api/admin/runaways/open")
    public RecordSummaryService.OpenRunaways open(@RequestParam(defaultValue = "0") int page,
                                                  @RequestParam(defaultValue = "50") int size) {
        return summaries.openRunaways(page, size);
    }
}

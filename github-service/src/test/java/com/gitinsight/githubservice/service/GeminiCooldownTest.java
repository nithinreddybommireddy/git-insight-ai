package com.gitinsight.githubservice.service;

import org.junit.jupiter.api.Test;
import static org.junit.jupiter.api.Assertions.assertEquals;

class GeminiCooldownTest {
    @Test
    void locationAndAuthorizationFailuresBackOff() {
        assertEquals(300_000L, GeminiService.cooldownMillis(400, "User location is not supported for the API use"));
        assertEquals(300_000L, GeminiService.cooldownMillis(401, null));
        assertEquals(300_000L, GeminiService.cooldownMillis(403, null));
    }

    @Test
    void transientFailuresBackOff() {
        assertEquals(60_000L, GeminiService.cooldownMillis(429, null));
        assertEquals(30_000L, GeminiService.cooldownMillis(503, null));
    }

    @Test
    void unrelatedBadRequestsDoNotBlockOtherRequests() {
        assertEquals(0L, GeminiService.cooldownMillis(400, "Invalid prompt"));
        assertEquals(0L, GeminiService.cooldownMillis(400, null));
    }
}

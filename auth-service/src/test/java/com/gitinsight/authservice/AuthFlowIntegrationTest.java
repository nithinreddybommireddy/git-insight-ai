package com.gitinsight.authservice;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.gitinsight.authservice.entity.User;
import com.gitinsight.authservice.repository.RecruiterNoteRepository;
import com.gitinsight.authservice.repository.SavedCandidateRepository;
import com.gitinsight.authservice.repository.UserRepository;
import com.gitinsight.authservice.security.FixedWindowRateLimiter;
import com.gitinsight.authservice.security.InMemoryFixedWindowRateLimiter;
import com.gitinsight.authservice.security.InMemoryOAuthStateStore;
import com.gitinsight.authservice.security.OAuthStateStore;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.context.TestConfiguration;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Primary;
import org.springframework.http.HttpHeaders;
import org.springframework.http.HttpMethod;
import org.springframework.http.MediaType;
import org.springframework.security.crypto.password.PasswordEncoder;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.client.MockRestServiceServer;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.test.web.servlet.MvcResult;
import org.springframework.web.client.RestClient;
import org.springframework.web.util.UriComponentsBuilder;

import java.util.List;
import java.util.UUID;

import static org.hamcrest.Matchers.hasSize;
import static org.springframework.security.test.web.servlet.request.SecurityMockMvcRequestPostProcessors.csrf;
import static org.springframework.test.web.client.match.MockRestRequestMatchers.header;
import static org.springframework.test.web.client.match.MockRestRequestMatchers.method;
import static org.springframework.test.web.client.match.MockRestRequestMatchers.requestTo;
import static org.springframework.test.web.client.response.MockRestResponseCreators.withSuccess;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.delete;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.put;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/**
 * Integration test for the full auth flow through the real HTTP + security + JPA stack
 * (H2 in PostgreSQL mode): register → login → JWT → /me → refresh → role authorization →
 * recruiter module (save candidates, notes, bookmarks, stats).
 */
@SpringBootTest
@AutoConfigureMockMvc
@ActiveProfiles("test")
class AuthFlowIntegrationTest {

    private static final String PASSWORD = "Sup3r-secret";

    @Autowired
    private JdbcTemplate jdbcTemplate;

    @Autowired
    private MockMvc mockMvc;

    @Autowired
    private ObjectMapper objectMapper;

    @Autowired
    private UserRepository userRepository;

    @Autowired
    private SavedCandidateRepository savedCandidateRepository;

    @Autowired
    private RecruiterNoteRepository recruiterNoteRepository;

    @Autowired
    private PasswordEncoder passwordEncoder;

    @AfterEach
    void cleanDb() {
        // Children (saved_candidates / recruiter_notes) reference users via FK — delete first.
        recruiterNoteRepository.deleteAll();
        savedCandidateRepository.deleteAll();
        userRepository.deleteAll();
    }

    @BeforeEach
    void resetGitHubMock() {
        StubGitHubConfig.github.reset();
    }

    // ── Helpers ──

    private String uniqueEmail() {
        return "user-" + UUID.randomUUID() + "@example.com";
    }

    private JsonNode register(String email, String password) throws Exception {
        MvcResult result = mockMvc.perform(post("/api/auth/register")
                        .contentType(MediaType.APPLICATION_JSON)
                        .content("{\"name\":\"Alice Dev\",\"email\":\"" + email
                                + "\",\"password\":\"" + password + "\"}"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.success").value(true))
                .andReturn();
        return objectMapper.readTree(result.getResponse().getContentAsString()).path("data");
    }

    /** The HttpOnly access-token cookie set by a successful login. */
    private String loginToken(String email, String password) throws Exception {
        MvcResult result = mockMvc.perform(post("/api/auth/login")
                        .contentType(MediaType.APPLICATION_JSON)
                        .content("{\"email\":\"" + email + "\",\"password\":\"" + password + "\"}"))
                .andExpect(status().isOk())
                .andReturn();
        return cookieValue(result.getResponse().getHeaders("Set-Cookie"), "gitinsight_access_token");
    }

    /** The HttpOnly refresh-token cookie set by a successful login. */
    private String loginRefreshToken(String email, String password) throws Exception {
        MvcResult result = mockMvc.perform(post("/api/auth/login")
                        .contentType(MediaType.APPLICATION_JSON)
                        .content("{\"email\":\"" + email + "\",\"password\":\"" + password + "\"}"))
                .andExpect(status().isOk())
                .andReturn();
        return cookieValue(result.getResponse().getHeaders("Set-Cookie"), "gitinsight_refresh_token");
    }

    private User createUser(String email, User.Role role) {
        User user = new User();
        user.setEmail(email);
        user.setPassword(passwordEncoder.encode(PASSWORD));
        user.setName("Test " + role);
        user.setRole(role);
        user.setEnabled(true);
        return userRepository.save(user);
    }

    // ── Registration ──

    @Test
    void registerPersistsUserAndDeliversTokensOnlyViaCookies() throws Exception {
        String email = uniqueEmail();
        MvcResult result = mockMvc.perform(post("/api/auth/register")
                        .contentType(MediaType.APPLICATION_JSON)
                        .content("{\"name\":\"Alice Dev\",\"email\":\"" + email
                                + "\",\"password\":\"" + PASSWORD + "\"}"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.success").value(true))
                .andReturn();

        JsonNode data = objectMapper.readTree(result.getResponse().getContentAsString()).path("data");
        // Tokens are HttpOnly-cookie-only: the JSON body must never expose them
        // (any page JS could otherwise read them).
        org.assertj.core.api.Assertions.assertThat(data.path("token").isMissingNode()).isTrue();
        org.assertj.core.api.Assertions.assertThat(data.path("refreshToken").isMissingNode()).isTrue();
        org.assertj.core.api.Assertions.assertThat(data.path("user").path("email").asText()).isEqualTo(email);
        org.assertj.core.api.Assertions.assertThat(data.path("user").path("role").asText()).isEqualTo("USER");
        org.assertj.core.api.Assertions.assertThat(userRepository.findByEmail(email)).isPresent();
        org.assertj.core.api.Assertions.assertThat(jdbcTemplate.queryForObject(
                "select count(*) from gitinsight_auth.users where email = ?", Integer.class, email))
                .isEqualTo(1);
        org.assertj.core.api.Assertions.assertThat(jdbcTemplate.queryForObject(
                "select count(*) from information_schema.tables where table_schema = 'public' and table_name = 'users'",
                Integer.class)).isZero();

        List<String> setCookies = result.getResponse().getHeaders("Set-Cookie");
        org.assertj.core.api.Assertions.assertThat(
                cookieValue(setCookies, "gitinsight_access_token")).isNotBlank();
        org.assertj.core.api.Assertions.assertThat(
                cookieValue(setCookies, "gitinsight_refresh_token")).isNotBlank();
    }

    @Test
    void duplicateEmailRejected() throws Exception {
        String email = uniqueEmail();
        register(email, PASSWORD);

        mockMvc.perform(post("/api/auth/register")
                        .contentType(MediaType.APPLICATION_JSON)
                        .content("{\"name\":\"Clone\",\"email\":\"" + email
                                + "\",\"password\":\"" + PASSWORD + "\"}"))
                .andExpect(status().isBadRequest())
                .andExpect(jsonPath("$.success").value(false));
    }

    @Test
    void invalidRegisterBodyFailsValidation() throws Exception {
        mockMvc.perform(post("/api/auth/register")
                        .contentType(MediaType.APPLICATION_JSON)
                        .content("{\"name\":\"\",\"email\":\"not-an-email\",\"password\":\"123\"}"))
                .andExpect(status().isBadRequest());
    }

    // ── Login ──

    @Test
    void loginReturnsTokensForValidCredentials() throws Exception {
        String email = uniqueEmail();
        register(email, PASSWORD);

        MvcResult login = mockMvc.perform(post("/api/auth/login")
                        .contentType(MediaType.APPLICATION_JSON)
                        .content("{\"email\":\"" + email + "\",\"password\":\"" + PASSWORD + "\"}"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.success").value(true))
                .andExpect(jsonPath("$.data.user.email").value(email))
                .andExpect(jsonPath("$.data.token").doesNotExist())
                .andExpect(jsonPath("$.data.refreshToken").doesNotExist())
                .andReturn();
        List<String> setCookies = login.getResponse().getHeaders("Set-Cookie");
        org.assertj.core.api.Assertions.assertThat(
                cookieValue(setCookies, "gitinsight_access_token")).isNotBlank();
        org.assertj.core.api.Assertions.assertThat(
                cookieValue(setCookies, "gitinsight_refresh_token")).isNotBlank();
    }

    @Test
    void loginWithWrongPasswordRejected() throws Exception {
        String email = uniqueEmail();
        register(email, PASSWORD);

        mockMvc.perform(post("/api/auth/login")
                        .contentType(MediaType.APPLICATION_JSON)
                        .content("{\"email\":\"" + email + "\",\"password\":\"wrong-password\"}"))
                .andExpect(status().isUnauthorized())
                .andExpect(jsonPath("$.success").value(false));
    }

    // ── /me + token enforcement ──

    @Test
    void meRequiresBearerToken() throws Exception {
        mockMvc.perform(get("/api/auth/me"))
                .andExpect(status().isUnauthorized());

        String email = uniqueEmail();
        register(email, PASSWORD);
        String token = loginToken(email, PASSWORD);

        mockMvc.perform(get("/api/auth/me").header("Authorization", "Bearer " + token))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.data.email").value(email))
                .andExpect(jsonPath("$.data.role").value("USER"));
    }

    // ── HttpOnly cookie session transport ──

    @Test
    void loginSetsHttpOnlyCookiesAndCookieAuthenticatesMe() throws Exception {
        String email = uniqueEmail();
        register(email, PASSWORD);

        // Login sets both session cookies — HttpOnly, path-scoped, SameSite=Lax.
        MvcResult login = mockMvc.perform(post("/api/auth/login")
                        .contentType(MediaType.APPLICATION_JSON)
                        .content("{\"email\":\"" + email + "\",\"password\":\"" + PASSWORD + "\"}"))
                .andExpect(status().isOk())
                .andReturn();
        List<String> setCookies = login.getResponse().getHeaders("Set-Cookie");
        String accessCookie = cookieValue(setCookies, "gitinsight_access_token");
        String refreshCookie = cookieValue(setCookies, "gitinsight_refresh_token");
        org.assertj.core.api.Assertions.assertThat(accessCookie).isNotBlank();
        org.assertj.core.api.Assertions.assertThat(refreshCookie).isNotBlank();
        org.assertj.core.api.Assertions.assertThat(setCookies.toString())
                .contains("HttpOnly")
                .contains("SameSite=Lax");

        // The HttpOnly access cookie alone authenticates /me — no Authorization header.
        mockMvc.perform(get("/api/auth/me")
                        .cookie(new jakarta.servlet.http.Cookie("gitinsight_access_token", accessCookie)))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.data.email").value(email));

        // The refresh cookie alone is rejected as a bearer token (type=refresh).
        mockMvc.perform(get("/api/auth/me")
                        .cookie(new jakarta.servlet.http.Cookie("gitinsight_access_token", refreshCookie)))
                .andExpect(status().isUnauthorized());
    }

    @Test
    void logoutClearsSessionCookies() throws Exception {
        String email = uniqueEmail();
        register(email, PASSWORD);

        MvcResult login = mockMvc.perform(post("/api/auth/login")
                        .contentType(MediaType.APPLICATION_JSON)
                        .content("{\"email\":\"" + email + "\",\"password\":\"" + PASSWORD + "\"}"))
                .andExpect(status().isOk())
                .andReturn();

        // Logout expires both session cookies (Max-Age=0 → the browser drops them).
        mockMvc.perform(post("/api/auth/logout"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.success").value(true))
                .andExpect(result -> org.assertj.core.api.Assertions.assertThat(
                        result.getResponse().getHeaders("Set-Cookie").toString())
                        .contains("Max-Age=0")
                        .contains("gitinsight_access_token=")
                        .contains("gitinsight_refresh_token="));

        // Without the session cookies the request is anonymous (the browser has
        // dropped them; a stateless JWT itself lives until expiry, which is why
        // logout must clear the client-side cookie).
        mockMvc.perform(get("/api/auth/me"))
                .andExpect(status().isUnauthorized());
    }

    @Test
    void refreshReadsTokenFromCookieWhenBodyIsEmpty() throws Exception {
        String email = uniqueEmail();
        register(email, PASSWORD);
        String refreshToken = loginRefreshToken(email, PASSWORD);

        MvcResult refresh = mockMvc.perform(post("/api/auth/refresh")
                        .contentType(MediaType.APPLICATION_JSON)
                        .content("{}")
                        .cookie(new jakarta.servlet.http.Cookie("gitinsight_refresh_token", refreshToken)))
                .andExpect(status().isOk())
                .andReturn();
        org.assertj.core.api.Assertions.assertThat(
                cookieValue(refresh.getResponse().getHeaders("Set-Cookie"), "gitinsight_access_token"))
                .isNotBlank();
    }

    // ── Refresh ──

    @Test
    void refreshExchangesRefreshTokenForNewCookies() throws Exception {
        String email = uniqueEmail();
        register(email, PASSWORD);
        String refreshToken = loginRefreshToken(email, PASSWORD);

        MvcResult refresh = mockMvc.perform(post("/api/auth/refresh")
                        .contentType(MediaType.APPLICATION_JSON)
                        .content("{\"refreshToken\":\"" + refreshToken + "\"}"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.success").value(true))
                .andExpect(jsonPath("$.data.token").doesNotExist())
                .andExpect(jsonPath("$.data.user.email").value(email))
                .andReturn();
        List<String> setCookies = refresh.getResponse().getHeaders("Set-Cookie");
        org.assertj.core.api.Assertions.assertThat(
                cookieValue(setCookies, "gitinsight_access_token")).isNotBlank();
        org.assertj.core.api.Assertions.assertThat(
                cookieValue(setCookies, "gitinsight_refresh_token")).isNotBlank();
    }

    @Test
    void refreshWithInvalidTokenRejected() throws Exception {
        mockMvc.perform(post("/api/auth/refresh")
                        .contentType(MediaType.APPLICATION_JSON)
                        .content("{\"refreshToken\":\"not-a-real-token\"}"))
                .andExpect(status().isUnauthorized())
                .andExpect(jsonPath("$.success").value(false));
    }

    // ── Disabled-account lifecycle ──

    @Test
    void disabledUserCannotRefreshOrUseSession() throws Exception {
        String email = uniqueEmail();
        register(email, PASSWORD);
        String accessToken = loginToken(email, PASSWORD);
        String refreshToken = loginRefreshToken(email, PASSWORD);

        // Sanity: the fresh session works.
        mockMvc.perform(get("/api/auth/me")
                        .cookie(new jakarta.servlet.http.Cookie("gitinsight_access_token", accessToken)))
                .andExpect(status().isOk());

        // Admin disables the account: login is rejected…
        userRepository.findByEmail(email).ifPresent(u -> {
            u.setEnabled(false);
            userRepository.save(u);
        });

        mockMvc.perform(post("/api/auth/login")
                        .contentType(MediaType.APPLICATION_JSON)
                        .content("{\"email\":\"" + email + "\",\"password\":\"" + PASSWORD + "\"}"))
                .andExpect(status().isUnauthorized());

        // …the refresh token can no longer mint a new session…
        mockMvc.perform(post("/api/auth/refresh")
                        .contentType(MediaType.APPLICATION_JSON)
                        .content("{\"refreshToken\":\"" + refreshToken + "\"}"))
                .andExpect(status().isUnauthorized())
                .andExpect(jsonPath("$.success").value(false));

        // …and /me treats the still-valid access cookie as unauthenticated.
        mockMvc.perform(get("/api/auth/me")
                        .cookie(new jakarta.servlet.http.Cookie("gitinsight_access_token", accessToken)))
                .andExpect(status().isUnauthorized());
    }

    // ── Role authorization ──

    @Test
    void recruiterEndpointsRejectUserRole() throws Exception {
        String email = uniqueEmail();
        register(email, PASSWORD);
        String token = loginToken(email, PASSWORD);

        mockMvc.perform(get("/api/recruiter/stats")
                        .header("Authorization", "Bearer " + token))
                .andExpect(status().isForbidden());
    }

    @Test
    void recruiterFlowSaveNoteBookmarkStats() throws Exception {
        String email = uniqueEmail();
        createUser(email, User.Role.RECRUITER);
        String token = loginToken(email, PASSWORD);

        // Save a candidate
        mockMvc.perform(post("/api/recruiter/candidates/save")
                        .header("Authorization", "Bearer " + token)
                        .with(csrf())
                        .contentType(MediaType.APPLICATION_JSON)
                        .content("{\"username\":\"octocat\",\"name\":\"Octo Cat\",\"score\":87}"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.success").value(true))
                .andExpect(jsonPath("$.data.candidateUsername").value("octocat"))
                .andExpect(jsonPath("$.data.recruiter.password").doesNotExist());

        // List saved candidates (recruiter identity must NOT leak the password hash)
        mockMvc.perform(get("/api/recruiter/candidates")
                        .header("Authorization", "Bearer " + token))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.data", hasSize(1)))
                .andExpect(jsonPath("$.data[0].candidateUsername").value("octocat"))
                .andExpect(jsonPath("$.data[0].recruiter.password").doesNotExist());

        // Add + list a note
        mockMvc.perform(post("/api/recruiter/candidates/octocat/notes")
                        .header("Authorization", "Bearer " + token)
                        .with(csrf())
                        .contentType(MediaType.APPLICATION_JSON)
                        .content("{\"title\":\"Strong backend\",\"content\":\"Good Spring experience.\"}"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.success").value(true));

        mockMvc.perform(get("/api/recruiter/candidates/octocat/notes")
                        .header("Authorization", "Bearer " + token))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.data", hasSize(1)))
                .andExpect(jsonPath("$.data[0].title").value("Strong backend"));

        // Toggle bookmark off
        mockMvc.perform(put("/api/recruiter/candidates/octocat/bookmark")
                        .header("Authorization", "Bearer " + token)
                        .with(csrf())
                        .contentType(MediaType.APPLICATION_JSON)
                        .content("{\"bookmarked\":false}"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.data.bookmarked").value(false));

        // Stats reflect everything
        mockMvc.perform(get("/api/recruiter/stats")
                        .header("Authorization", "Bearer " + token))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.data.savedCandidates").value(1))
                .andExpect(jsonPath("$.data.totalNotes").value(1));

        // Remove the candidate
        mockMvc.perform(delete("/api/recruiter/candidates/octocat")
                        .header("Authorization", "Bearer " + token)
                        .with(csrf()))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.success").value(true));

        mockMvc.perform(get("/api/recruiter/candidates")
                        .header("Authorization", "Bearer " + token))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.data", hasSize(0)));
    }

    // ── OAuth entry point (public) ──

    @Test
    void githubOAuthEntryPointRedirectsToGitHubWithRandomState() throws Exception {
        MvcResult result = mockMvc.perform(get("/api/auth/oauth/github"))
                .andExpect(status().isFound())
                .andReturn();
        String location = result.getResponse().getHeader("Location");
        org.assertj.core.api.Assertions.assertThat(location)
                .isNotNull()
                .startsWith("https://github.com/login/oauth/authorize")
                .contains("client_id=test-client-id")
                .contains("redirect_uri=")
                .contains("state=");
        // The state must be a random token — never the frontend redirect URL itself.
        org.assertj.core.api.Assertions.assertThat(location).doesNotContain("localhost:5173");
    }

    @Test
    void githubOAuthCallbackRejectsUnknownState() throws Exception {
        mockMvc.perform(get("/api/auth/oauth/github/callback")
                        .param("code", "abc123")
                        .param("state", "forged-state"))
                .andExpect(status().isBadRequest())
                .andExpect(jsonPath("$.success").value(false));
    }

    // ── Full OAuth round trip (GitHub's token + user endpoints stubbed) ──

    @Test
    void githubOAuthFullFlowSetsHttpOnlyCookiesAndRedirectsWithoutTokens() throws Exception {
        // GitHub: exchange the one-time code for an access token.
        StubGitHubConfig.github.expect(requestTo("https://github.com/login/oauth/access_token"))
                .andExpect(method(HttpMethod.POST))
                .andExpect(header(HttpHeaders.CONTENT_TYPE, MediaType.APPLICATION_FORM_URLENCODED_VALUE))
                .andRespond(withSuccess(
                        "{\"access_token\":\"gho_test-token-123\",\"token_type\":\"bearer\",\"scope\":\"user:email,read:user\"}",
                        MediaType.APPLICATION_JSON));

        // GitHub: fetch the authenticated user's profile.
        StubGitHubConfig.github.expect(requestTo("https://api.github.com/user"))
                .andExpect(header(HttpHeaders.AUTHORIZATION, "Bearer gho_test-token-123"))
                .andRespond(withSuccess(
                        "{\"id\":999,\"login\":\"octocat\",\"name\":\"Octo Cat\",\"email\":\"octo@example.com\",\"avatar_url\":\"https://avatars.example/u.png\"}",
                        MediaType.APPLICATION_JSON));

        // 1. Entry point: 302 to GitHub with a random state.
        MvcResult entry = mockMvc.perform(get("/api/auth/oauth/github"))
                .andExpect(status().isFound())
                .andReturn();
        String authorizeUrl = entry.getResponse().getHeader("Location");
        org.assertj.core.api.Assertions.assertThat(authorizeUrl).isNotNull();
        String state = UriComponentsBuilder.fromUriString(authorizeUrl)
                .build().getQueryParams().getFirst("state");
        org.assertj.core.api.Assertions.assertThat(state).isNotBlank();

        // 2. Callback with the valid state: code exchanged, user upserted, and the
        //    browser redirected back to the frontend with a CLEAN URL — the JWTs
        //    ride exclusively in HttpOnly cookies, never in the query string.
        MvcResult callback = mockMvc.perform(get("/api/auth/oauth/github/callback")
                        .param("code", "one-time-code")
                        .param("state", state))
                .andExpect(status().isFound())
                .andReturn();
        String redirect = callback.getResponse().getHeader("Location");
        org.assertj.core.api.Assertions.assertThat(redirect)
                .isNotNull()
                .isEqualTo("http://localhost:5173/auth/callback");
        org.assertj.core.api.Assertions.assertThat(redirect)
                .doesNotContain("token=")
                .doesNotContain("refreshToken=");

        // Session cookies were set: HttpOnly, SameSite=Lax, path-scoped.
        List<String> setCookies = callback.getResponse().getHeaders("Set-Cookie");
        String accessCookie = cookieValue(setCookies, "gitinsight_access_token");
        String refreshCookie = cookieValue(setCookies, "gitinsight_refresh_token");
        org.assertj.core.api.Assertions.assertThat(accessCookie).isNotBlank();
        org.assertj.core.api.Assertions.assertThat(refreshCookie).isNotBlank();
        org.assertj.core.api.Assertions.assertThat(setCookies.toString())
                .contains("HttpOnly")
                .contains("SameSite=Lax");

        // The cookie authenticates the browser immediately (frontend /me call).
        mockMvc.perform(get("/api/auth/me")
                        .cookie(new jakarta.servlet.http.Cookie("gitinsight_access_token", accessCookie)))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.data.githubUsername").value("octocat"));

        // 3. The GitHub profile was upserted into the local account store.
        User saved = userRepository.findByGithubId(999L).orElseThrow();
        org.assertj.core.api.Assertions.assertThat(saved.getGithubUsername()).isEqualTo("octocat");
        org.assertj.core.api.Assertions.assertThat(saved.getEmail()).isEqualTo("octo@example.com");
        org.assertj.core.api.Assertions.assertThat(saved.getName()).isEqualTo("Octo Cat");
        org.assertj.core.api.Assertions.assertThat(saved.getRole()).isEqualTo(User.Role.USER);

        // 4. The state is single-use: replaying the same callback is rejected.
        mockMvc.perform(get("/api/auth/oauth/github/callback")
                        .param("code", "one-time-code")
                        .param("state", state))
                .andExpect(status().isBadRequest());
    }

    /**
     * Open-redirect regression: a caller-supplied {@code redirectUri} must never
     * become the post-login destination. The entry point ignores the parameter
     * entirely and always stores the configured frontend URI as the state target.
     */
    @Test
    void githubOAuthNeverRedirectsToCallerSuppliedUrls() throws Exception {
        // GitHub: exchange + profile (same stub pattern as the full-flow test).
        StubGitHubConfig.github.expect(requestTo("https://github.com/login/oauth/access_token"))
                .andExpect(method(HttpMethod.POST))
                .andRespond(withSuccess(
                        "{\"access_token\":\"gho_test-token-456\",\"token_type\":\"bearer\",\"scope\":\"user:email,read:user\"}",
                        MediaType.APPLICATION_JSON));
        StubGitHubConfig.github.expect(requestTo("https://api.github.com/user"))
                .andRespond(withSuccess(
                        "{\"id\":1000,\"login\":\"victim\",\"name\":\"Victim\",\"email\":\"victim@example.com\",\"avatar_url\":\"https://avatars.example/u.png\"}",
                        MediaType.APPLICATION_JSON));

        // A crafted entry link carrying an attacker-controlled redirectUri.
        MvcResult entry = mockMvc.perform(get("/api/auth/oauth/github")
                        .param("redirectUri", "https://evil.example.com/steal"))
                .andExpect(status().isFound())
                .andReturn();
        String authorizeUrl = entry.getResponse().getHeader("Location");
        org.assertj.core.api.Assertions.assertThat(authorizeUrl)
                .isNotNull()
                .doesNotContain("evil.example.com");
        String state = UriComponentsBuilder.fromUriString(authorizeUrl)
                .build().getQueryParams().getFirst("state");

        // The callback redirects to the configured frontend — never evil.example.com.
        MvcResult callback = mockMvc.perform(get("/api/auth/oauth/github/callback")
                        .param("code", "code-for-evil-attempt")
                        .param("state", state))
                .andExpect(status().isFound())
                .andReturn();
        String redirect = callback.getResponse().getHeader("Location");
        org.assertj.core.api.Assertions.assertThat(redirect)
                .isNotNull()
                .isEqualTo("http://localhost:5173/auth/callback")
                .doesNotContain("evil.example.com")
                .doesNotContain("token=");
    }

    private static String cookieValue(List<String> setCookies, String name) {
        String prefix = name + "=";
        return setCookies.stream()
                .filter(c -> c.startsWith(prefix))
                .findFirst()
                .map(c -> c.substring(prefix.length(), c.indexOf(';')))
                .orElse("");
    }

    /**
     * Replaces the auto-configured {@link RestClient.Builder} with one bound to a
     * {@link MockRestServiceServer}, so the OAuth flow's calls to GitHub's token
     * and user endpoints can be stubbed while every other layer runs for real.
     */
    @TestConfiguration
    static class StubGitHubConfig {

        static MockRestServiceServer github;

        @Bean
        @Primary
        RestClient.Builder stubGitHubRestClientBuilder() {
            RestClient.Builder builder = RestClient.builder();
            github = MockRestServiceServer.bindTo(builder).build();
            return builder;
        }

        // The production beans are Redis-backed; the integration suite has no
        // Redis, so swap in in-memory fakes that mirror the same semantics.
        @Bean
        @Primary
        FixedWindowRateLimiter fixedWindowRateLimiter() {
            return new InMemoryFixedWindowRateLimiter(60_000L);
        }

        @Bean
        @Primary
        OAuthStateStore oauthStateStore() {
            return new InMemoryOAuthStateStore();
        }
    }
}

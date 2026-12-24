package com.bilpark.backend.common;

import jakarta.servlet.FilterChain;
import jakarta.servlet.ServletException;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import org.springframework.core.Ordered;
import org.springframework.core.annotation.Order;
import org.springframework.stereotype.Component;
import org.springframework.web.filter.OncePerRequestFilter;

import java.io.IOException;

/** Counts 5xx answers for /api/health. Outside the security chain, so the 503s written by the security filters count too. */
@Component
@Order(Ordered.HIGHEST_PRECEDENCE + 1)
public class ServerErrorCountFilter extends OncePerRequestFilter {

    private final ServerSignals signals;

    public ServerErrorCountFilter(ServerSignals signals) {
        this.signals = signals;
    }

    @Override
    protected void doFilterInternal(HttpServletRequest request, HttpServletResponse response, FilterChain chain)
            throws ServletException, IOException {
        boolean finished = false;
        try {
            chain.doFilter(request, response);
            finished = true;
        } finally {
            // an exception that escapes the chain is answered with 500 by the container
            if (!finished || response.getStatus() >= 500) signals.serverError();
        }
    }
}

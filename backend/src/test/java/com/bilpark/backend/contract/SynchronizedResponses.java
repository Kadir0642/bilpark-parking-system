package com.bilpark.backend.contract;

import jakarta.servlet.Filter;
import jakarta.servlet.ServletOutputStream;
import jakarta.servlet.http.HttpServletResponse;
import jakarta.servlet.http.HttpServletResponseWrapper;
import org.springframework.boot.test.context.TestConfiguration;
import org.springframework.boot.web.servlet.FilterRegistrationBean;
import org.springframework.context.annotation.Bean;
import org.springframework.core.Ordered;

import java.io.IOException;
import java.util.Collection;

/**
 * MockHttpServletResponse iş parçacığı güvenli değildir. Sunucu canlı akışa ilk kareyi ayrı bir parçacıktan
 * yazarsa, istek parçacığı güvenlik başlıklarını eklerken aynı başlık tablosu iki yerden değişir
 * (ConcurrentModificationException, ya da hiç kare yazılmamış bir akış). Bu süzgeç başlık işlemlerini yanıt
 * başına sıraya sokar; sözleşme beklentilerine dokunmaz.
 */
@TestConfiguration(proxyBeanMethods = false)
class SynchronizedResponses {

    @Bean
    static FilterRegistrationBean<Filter> synchronizedResponseFilter() {
        FilterRegistrationBean<Filter> bean = new FilterRegistrationBean<>(
                (request, response, chain) -> chain.doFilter(request, new Guarded((HttpServletResponse) response)));
        bean.setOrder(Ordered.HIGHEST_PRECEDENCE); // güvenlik zincirinin de dışında
        return bean;
    }

    private static final class Guarded extends HttpServletResponseWrapper {
        Guarded(HttpServletResponse response) {
            super(response);
        }

        @Override public synchronized void setHeader(String name, String value) { super.setHeader(name, value); }
        @Override public synchronized void addHeader(String name, String value) { super.addHeader(name, value); }
        @Override public synchronized void setIntHeader(String name, int value) { super.setIntHeader(name, value); }
        @Override public synchronized void addIntHeader(String name, int value) { super.addIntHeader(name, value); }
        @Override public synchronized void setDateHeader(String name, long value) { super.setDateHeader(name, value); }
        @Override public synchronized void addDateHeader(String name, long value) { super.addDateHeader(name, value); }
        @Override public synchronized boolean containsHeader(String name) { return super.containsHeader(name); }
        @Override public synchronized String getHeader(String name) { return super.getHeader(name); }
        @Override public synchronized Collection<String> getHeaders(String name) { return super.getHeaders(name); }
        @Override public synchronized Collection<String> getHeaderNames() { return super.getHeaderNames(); }
        @Override public synchronized void setStatus(int status) { super.setStatus(status); }
        @Override public synchronized void setContentType(String type) { super.setContentType(type); }
        @Override public synchronized String getContentType() { return super.getContentType(); }
        @Override public synchronized void setCharacterEncoding(String encoding) { super.setCharacterEncoding(encoding); }
        @Override public synchronized String getCharacterEncoding() { return super.getCharacterEncoding(); }
        @Override public synchronized void setContentLength(int length) { super.setContentLength(length); }
        @Override public synchronized void setContentLengthLong(long length) { super.setContentLengthLong(length); }
        @Override public synchronized void flushBuffer() throws IOException { super.flushBuffer(); }
        @Override public synchronized ServletOutputStream getOutputStream() throws IOException { return super.getOutputStream(); }
    }
}

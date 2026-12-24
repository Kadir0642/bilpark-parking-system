package com.bilpark.backend.sql;

import org.springframework.beans.factory.config.BeanPostProcessor;
import org.springframework.boot.test.context.TestConfiguration;
import org.springframework.context.annotation.Bean;

import javax.sql.DataSource;
import java.lang.reflect.InvocationHandler;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.lang.reflect.Proxy;
import java.sql.CallableStatement;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.ArrayList;
import java.util.List;
import java.util.SortedMap;
import java.util.TreeMap;

/**
 * Records every statement the calling thread sends to the database (Hibernate and JdbcTemplate alike), so a test can
 * pin how many round trips a request costs. Usage: {@code @Import(SqlRecorder.Config.class)} and
 * {@code SqlRecorder.record(() -> mvc.perform(...))}. Background threads (device trace, live events) are not counted.
 */
public final class SqlRecorder {

    /** One executed statement; params are the bound values by position. */
    public record Stmt(String sql, SortedMap<Integer, Object> params) {}

    /** What one call did. Every statement is a round trip, and so is every commit. */
    public record Recording(List<Stmt> statements, int commits) {
        public int count() {
            return statements.size();
        }

        /** Statements whose SQL contains the text (case ignored). */
        public long count(String text) {
            return statements.stream().filter(s -> s.sql().toLowerCase(java.util.Locale.ROOT)
                    .contains(text.toLowerCase(java.util.Locale.ROOT))).count();
        }

        @Override
        public String toString() {
            StringBuilder sb = new StringBuilder(count() + " statements, " + commits + " commits");
            for (Stmt s : statements) sb.append("\n  ").append(s.sql().replaceAll("\\s+", " "));
            return sb.toString();
        }
    }

    @FunctionalInterface
    public interface Work {
        void run() throws Exception;
    }

    @TestConfiguration(proxyBeanMethods = false)
    public static class Config {
        @Bean
        static BeanPostProcessor sqlRecorderDataSource() {
            return new BeanPostProcessor() {
                @Override
                public Object postProcessAfterInitialization(Object bean, String name) {
                    return bean instanceof DataSource ds ? wrap(ds) : bean;
                }
            };
        }
    }

    private static final class Log {
        final List<Stmt> statements = new ArrayList<>();
        int commits;
    }

    private static final ThreadLocal<Log> CURRENT = new ThreadLocal<>();

    private SqlRecorder() {}

    public static Recording record(Work work) throws Exception {
        if (CURRENT.get() != null) throw new IllegalStateException("already recording");
        Log log = new Log();
        CURRENT.set(log);
        try {
            work.run();
        } finally {
            CURRENT.remove();
        }
        return new Recording(List.copyOf(log.statements), log.commits);
    }

    private static DataSource wrap(DataSource target) {
        return proxy(DataSource.class, target, (method, args, result) ->
                result instanceof Connection c ? wrap(c) : result);
    }

    private static Connection wrap(Connection target) {
        return proxy(Connection.class, target, (method, args, result) -> {
            if (method.getName().equals("commit") && CURRENT.get() != null) CURRENT.get().commits++;
            if (result instanceof CallableStatement) return result; // not used by this application
            if (result instanceof PreparedStatement ps) return wrap(PreparedStatement.class, ps, (String) args[0]);
            if (result instanceof Statement st) return wrap(Statement.class, st, null);
            return result;
        });
    }

    private static <T extends Statement> T wrap(Class<T> type, T target, String preparedSql) {
        SortedMap<Integer, Object> params = new TreeMap<>();
        return proxy(type, target, (method, args, result) -> {
            String name = method.getName();
            if (name.startsWith("set") && args != null && args.length >= 2 && args[0] instanceof Integer i) {
                params.put(i, name.equals("setNull") ? null : args[1]);
            } else if (name.startsWith("execute") && CURRENT.get() != null) {
                String sql = args != null && args.length > 0 && args[0] instanceof String s ? s : preparedSql;
                CURRENT.get().statements.add(new Stmt(sql, new TreeMap<>(params)));
            }
            return result;
        });
    }

    private interface After {
        Object apply(Method method, Object[] args, Object result) throws SQLException;
    }

    private static <T> T proxy(Class<T> type, T target, After after) {
        InvocationHandler h = (self, method, args) -> {
            Object result;
            try {
                result = method.invoke(target, args);
            } catch (InvocationTargetException e) {
                throw e.getCause();
            }
            return after.apply(method, args, result);
        };
        return type.cast(Proxy.newProxyInstance(SqlRecorder.class.getClassLoader(), new Class<?>[]{type}, h));
    }
}

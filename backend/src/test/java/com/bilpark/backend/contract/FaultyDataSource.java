package com.bilpark.backend.contract;

import org.springframework.beans.factory.config.BeanPostProcessor;
import org.springframework.boot.test.context.TestConfiguration;
import org.springframework.context.annotation.Bean;
import org.springframework.jdbc.datasource.DelegatingDataSource;

import javax.sql.DataSource;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Proxy;
import java.sql.Connection;
import java.sql.SQLException;
import java.sql.SQLTransientConnectionException;

/**
 * Veritabanı arızasını DataSource katmanında üretir: sunucunun sınıf ve metot adlarından bağımsızdır.
 * Arıza yalnız onu kuran iş parçacığını etkiler (MockMvc isteği aynı parçacıkta koşar).
 */
@TestConfiguration(proxyBeanMethods = false)
class FaultyDataSource {

    private static final ThreadLocal<Boolean> DOWN = new ThreadLocal<>();
    private static final ThreadLocal<String> LOCKED_TABLE = new ThreadLocal<>();

    /** Havuzdan bağlantı alınamaz. */
    static void databaseDown() {
        DOWN.set(true);
    }

    /** Bu tabloya dokunan sorgu kilit çakışmasıyla düşer (SQLState 40001). */
    static void lockConflictOn(String table) {
        LOCKED_TABLE.set(table);
    }

    static void heal() {
        DOWN.remove();
        LOCKED_TABLE.remove();
    }

    @Bean
    static BeanPostProcessor faultInjection() {
        return new BeanPostProcessor() {
            @Override
            public Object postProcessAfterInitialization(Object bean, String beanName) {
                if (!(bean instanceof DataSource target)) return bean;
                return new DelegatingDataSource(target) {
                    @Override
                    public Connection getConnection() throws SQLException {
                        if (DOWN.get() != null) throw new SQLTransientConnectionException("test: bağlantı yok", "08001");
                        Connection connection = super.getConnection();
                        String table = LOCKED_TABLE.get();
                        return table == null ? connection : locking(connection, table);
                    }
                };
            }
        };
    }

    private static Connection locking(Connection target, String table) {
        return (Connection) Proxy.newProxyInstance(Connection.class.getClassLoader(), new Class<?>[]{Connection.class},
                (proxy, method, args) -> {
                    if (method.getName().startsWith("prepare") && String.valueOf(args[0]).contains(table)) {
                        throw new SQLException("test: kilit çakışması", "40001");
                    }
                    try {
                        return method.invoke(target, args);
                    } catch (InvocationTargetException e) {
                        throw e.getCause();
                    }
                });
    }
}

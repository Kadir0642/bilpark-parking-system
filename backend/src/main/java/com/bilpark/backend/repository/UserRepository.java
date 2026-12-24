package com.bilpark.backend.repository;

import com.bilpark.backend.model.Role;
import com.bilpark.backend.model.User;
import jakarta.persistence.LockModeType;
import org.springframework.data.jpa.repository.EntityGraph;
import org.springframework.data.jpa.repository.JpaRepository;
import org.springframework.data.jpa.repository.Lock;
import org.springframework.data.jpa.repository.Modifying;
import org.springframework.data.jpa.repository.Query;
import org.springframework.data.repository.query.Param;
import org.springframework.stereotype.Repository;
import org.springframework.transaction.annotation.Transactional;

import java.time.LocalDateTime;
import java.util.List;
import java.util.Optional;

@Repository
public interface UserRepository extends JpaRepository<User, Long> {
    /** With the zone in the same query: every officer request reads its user here (zone access check). */
    @EntityGraph(attributePaths = "assignedZone", type = EntityGraph.EntityGraphType.LOAD)
    Optional<User> findByUsername(String username);

    boolean existsByUsername(String username);

    boolean existsByRole(Role role);

    List<User> findByRole(Role role);

    /** Fresh copy with the row locked until the transaction ends (password change, opening a shift). */
    @Lock(LockModeType.PESSIMISTIC_WRITE)
    @Query("SELECT u FROM User u WHERE u.id = :id")
    Optional<User> findByIdForUpdate(@Param("id") Long id);

    /**
     * Login / logout time only. Saving the whole entity here could write back an old password, zone or active flag
     * over a change an admin made in the meantime. Not part of authentication, so the auth cache needs no eviction.
     */
    @Transactional
    @Modifying
    @Query("UPDATE User u SET u.lastLoginTime = :time WHERE u.id = :id")
    void updateLastLoginTime(@Param("id") Long id, @Param("time") LocalDateTime time);
}

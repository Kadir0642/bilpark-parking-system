package com.bilpark.backend.repository;

import com.bilpark.backend.model.CheckInRequest;
import org.springframework.data.jpa.repository.JpaRepository;
import org.springframework.data.jpa.repository.Modifying;
import org.springframework.data.jpa.repository.Query;
import org.springframework.data.repository.query.Param;
import org.springframework.stereotype.Repository;

import java.time.LocalDateTime;

@Repository
public interface CheckInRequestRepository extends JpaRepository<CheckInRequest, String> {

    /**
     * Plain INSERT. save() would first SELECT the row, because the id is assigned by the client and not generated.
     * A request id that already exists ends in DataIntegrityViolationException, as with save().
     */
    @Modifying
    @Query("INSERT INTO CheckInRequest (requestId, plate, parkSpotId, createdAt) "
            + "VALUES (:requestId, :plate, :parkSpotId, :createdAt)")
    void insert(@Param("requestId") String requestId, @Param("plate") String plate,
                @Param("parkSpotId") Long parkSpotId, @Param("createdAt") LocalDateTime createdAt);
}

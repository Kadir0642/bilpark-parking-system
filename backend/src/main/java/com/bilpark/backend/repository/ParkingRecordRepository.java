package com.bilpark.backend.repository;

import com.bilpark.backend.model.ParkingRecord;
import com.bilpark.backend.model.StreetLocation;
import com.bilpark.backend.model.ParkingStatus;
import jakarta.persistence.LockModeType;
import org.springframework.data.domain.Page;
import org.springframework.data.domain.Pageable;
import org.springframework.data.jpa.repository.EntityGraph;
import org.springframework.data.jpa.repository.JpaRepository;
import org.springframework.data.jpa.repository.Lock;
import org.springframework.data.jpa.repository.Query;
import org.springframework.data.repository.query.Param;
import org.springframework.stereotype.Repository;

import java.time.LocalDateTime;
import java.util.List;
import java.util.Optional;

//Muhasebe işleri sorguları/giriş-çıkış kayıtları ile ilgilenir.
// Ciro sorguları yalnızca PAID kayıtları toplar: ödenmemiş kaçak borçlar (RUNAWAY) ciro değildir.
// Tarih aralıkları yarı açıktır: start <= zaman < end.
@Repository // Veritabani islerinden sorumlu | interface seçmemizin sebebi sadece Spring'e ne istediğimizi söyleriz o SQL kodunu Runtime da kendisi yazar.
public interface ParkingRecordRepository extends JpaRepository<ParkingRecord, Long> //Mirasi ParkingRecord tablosu üzerinde kullanıcaz | Long -> tablonun ID'si bir sayidir
{

    // 1. Toplam Ciro (yalnızca tahsil edilmiş kayıtlar)
    @Query("SELECT COALESCE(SUM(r.fee), 0) FROM ParkingRecord r WHERE r.status = com.bilpark.backend.model.ParkingStatus.PAID")
    Double getTotalIncome();

    //2. Belirli İki Tarih Arasındaki Ciroyu Topla (çıkış zamanına göre)
    @Query("SELECT COALESCE(SUM(r.fee), 0) FROM ParkingRecord r WHERE r.status = com.bilpark.backend.model.ParkingStatus.PAID AND r.exitTime >= :start AND r.exitTime < :end")
    Double getIncomeByDateRange(@Param("start") LocalDateTime start, @Param("end") LocalDateTime end);

    // 2.0.1 Dört dönemin cirosu tek okumada: tek satır [gün, hafta, ay, yıl], kaydı olmayan dönem null.
    // [from, to) dört dönemi de kapsamalıdır; başlangıcı bitişinden önce olmayan dönem boştur.
    @Query("SELECT SUM(r.fee) FILTER (WHERE r.exitTime >= :dayFrom AND r.exitTime < :dayTo), "
            + "SUM(r.fee) FILTER (WHERE r.exitTime >= :weekFrom AND r.exitTime < :weekTo), "
            + "SUM(r.fee) FILTER (WHERE r.exitTime >= :monthFrom AND r.exitTime < :monthTo), "
            + "SUM(r.fee) FILTER (WHERE r.exitTime >= :yearFrom AND r.exitTime < :yearTo) "
            + "FROM ParkingRecord r WHERE r.status = com.bilpark.backend.model.ParkingStatus.PAID "
            + "AND r.exitTime >= :from AND r.exitTime < :to")
    List<Object[]> sumPaidByPeriods(@Param("from") LocalDateTime from, @Param("to") LocalDateTime to,
                                    @Param("dayFrom") LocalDateTime dayFrom, @Param("dayTo") LocalDateTime dayTo,
                                    @Param("weekFrom") LocalDateTime weekFrom, @Param("weekTo") LocalDateTime weekTo,
                                    @Param("monthFrom") LocalDateTime monthFrom, @Param("monthTo") LocalDateTime monthTo,
                                    @Param("yearFrom") LocalDateTime yearFrom, @Param("yearTo") LocalDateTime yearTo);

    // 2.1 Vardiyaların cirosu tek sorguda: o kullanıcının o cihazdan, vardiya başından beri tahsil ettikleri.
    // [vardiya kimliği, ciro] satırları; tahsilatı olmayan vardiya listede yoktur.
    @Query("SELECT s.id, COALESCE(SUM(r.fee), 0) FROM Shift s JOIN ParkingRecord r "
            + "ON r.status = com.bilpark.backend.model.ParkingStatus.PAID AND r.collectedBy = s.user "
            + "AND r.deviceId = s.deviceId AND r.exitTime >= s.startTime AND r.exitTime < :end "
            + "WHERE s.id IN :shiftIds GROUP BY s.id")
    List<Object[]> sumPaidByShift(@Param("shiftIds") java.util.Collection<Long> shiftIds, @Param("end") LocalDateTime end);

    // 2.2 Araç tipine göre ciro: [kod, ciro, kayıt sayısı] satırları (kod null olabilir)
    @Query("SELECT r.vehicleType, COALESCE(SUM(r.fee), 0), COUNT(r) FROM ParkingRecord r WHERE r.status = com.bilpark.backend.model.ParkingStatus.PAID GROUP BY r.vehicleType")
    List<Object[]> sumPaidIncomeByVehicleType();

    // 2.3 Duruma göre kayıt sayısı: [ParkingStatus, Long] satırları
    @Query("SELECT r.status, COUNT(r) FROM ParkingRecord r GROUP BY r.status")
    List<Object[]> countByStatus();

    //3. Sadece seçilen cadde filtresi ile en son 50 kaydı, bizim parametreyle birebir eşleşen, En yeni en üstte olacak şekilde getirir.
    // Geçmiş kayıt sorgusu | Sistemi yormamak için sadece son 50 olayı getirdik
    @EntityGraph(attributePaths = "zone", type = EntityGraph.EntityGraphType.LOAD) // JSON yanıtında bölge var; open-in-view yok
    List<ParkingRecord> findTop50ByStreetOrderByEntryTimeDesc(StreetLocation street); // byregionAndNeighborhoodAndStreet -> WHERE | OrderByEntryTime ->EntryTime göre sıralar | Desc (Descending) ->En son giren araç en tepede ,Aşağı doğru giderek büyüyen [ Yeniden eskiye doğru]

    // 3.0 Aynı liste, tek durum için (telefonun Kaçaklar sekmesi): en yeni 200
    @EntityGraph(attributePaths = "zone", type = EntityGraph.EntityGraphType.LOAD)
    List<ParkingRecord> findTop200ByStreetAndStatusOrderByEntryTimeDesc(StreetLocation street, ParkingStatus status);

    // 3.1. Tüm caddelerdeki son 100 kaydı getir.
    @EntityGraph(attributePaths = "zone", type = EntityGraph.EntityGraphType.LOAD)
    List<ParkingRecord> findTop100ByOrderByEntryTimeDesc();

    // 3.2 Plakanın en son kapanan kaydı (eşzamanlı ikinci çıkış isteğine 409 vermek için)
    Optional<ParkingRecord> findTopByLicensePlateOrderByExitTimeDesc(String licensePlate);

    // 4. Plakaya ve Duruma Göre (Örn: Sadece KAÇANLARI) getir.
    // Bu sayede bir araç caddeye girdiğinde "Geçmişten kaçak borcu var mı? " diye sorabileceğiz.!
    List<ParkingRecord> findByLicensePlateAndStatus(String licensePlate, ParkingStatus status);

    // 4.1 Ödenmemiş kaçak borç toplamı, plaka başına tek sorguda: [String plate, Double debt] satırları
    @Query("SELECT r.licensePlate, COALESCE(SUM(r.fee), 0) FROM ParkingRecord r WHERE r.licensePlate IN :plates "
            + "AND r.status = com.bilpark.backend.model.ParkingStatus.RUNAWAY AND r.debtPaid = false GROUP BY r.licensePlate")
    List<Object[]> sumUnpaidRunawayDebtByPlate(@Param("plates") java.util.Collection<String> plates);

    // 5. Plakaya göre geçmiş fişler: en yeni 200 eşleşme. (Arama çubuğu için; temizlenmiş plaka veya parçası)
    @EntityGraph(attributePaths = "zone", type = EntityGraph.EntityGraphType.LOAD)
    List<ParkingRecord> findTop200ByLicensePlateContainingOrderByEntryTimeDesc(String platePart);

    // 6. Tarih aralığına göre tüm kayıtları getir (Excel indirme için, start <= entryTime < end)
    @EntityGraph(attributePaths = "zone", type = EntityGraph.EntityGraphType.LOAD)
    @Query("SELECT r FROM ParkingRecord r WHERE r.entryTime >= :start AND r.entryTime < :end ORDER BY r.entryTime DESC")
    List<ParkingRecord> findByEntryTimeRange(@Param("start") LocalDateTime start, @Param("end") LocalDateTime end);

    // 7. İptal edilmiş kayıtlar (cancelledAt azalan), start <= cancelledAt < end
    @Query(value = "SELECT r FROM ParkingRecord r WHERE r.status = com.bilpark.backend.model.ParkingStatus.CANCELLED "
            + "AND r.cancelledAt >= :start AND r.cancelledAt < :end ORDER BY r.cancelledAt DESC, r.id DESC",
            countQuery = "SELECT COUNT(r) FROM ParkingRecord r WHERE r.status = com.bilpark.backend.model.ParkingStatus.CANCELLED "
            + "AND r.cancelledAt >= :start AND r.cancelledAt < :end")
    Page<ParkingRecord> findCancelled(@Param("start") LocalDateTime start, @Param("end") LocalDateTime end, Pageable pageable);

    // 8. Bir kullanıcının kapattığı kayıtlar, çıkış saatine göre: [durum, ödeme yöntemi, adet, toplam ücret] satırları
    @Query("SELECT r.status, r.paymentMethod, COUNT(r), COALESCE(SUM(r.fee), 0) FROM ParkingRecord r "
            + "WHERE r.collectedBy.username = :username AND r.exitTime >= :start AND r.exitTime < :end "
            + "AND r.status IN (com.bilpark.backend.model.ParkingStatus.PAID, com.bilpark.backend.model.ParkingStatus.RUNAWAY) "
            + "GROUP BY r.status, r.paymentMethod")
    List<Object[]> sumByCollector(@Param("username") String username, @Param("start") LocalDateTime start,
                                  @Param("end") LocalDateTime end);

    // 9. Açık kaçak borcu, bütün kayıtlardan: tek satır [adet, toplam borç]
    @Query("SELECT COUNT(r), COALESCE(SUM(r.fee), 0) FROM ParkingRecord r "
            + "WHERE r.status = com.bilpark.backend.model.ParkingStatus.RUNAWAY AND r.debtPaid = false")
    List<Object[]> sumOpenRunaways();

    // 9.1 Aynı kayıtların bir sayfası, en yeni çıkış önce (adet yukarıdan gelir, ayrı sayım sorgusu yok)
    @EntityGraph(attributePaths = "zone", type = EntityGraph.EntityGraphType.LOAD)
    @Query("SELECT r FROM ParkingRecord r WHERE r.status = com.bilpark.backend.model.ParkingStatus.RUNAWAY "
            + "AND r.debtPaid = false ORDER BY r.exitTime DESC, r.id DESC")
    List<ParkingRecord> findOpenRunaways(Pageable pageable);

    // 10. Kaydı kilitleyerek oku (iptal): aynı kaydı iptal eden ikinci istek bekler, sonra iptal edilmiş halini görür
    @Lock(LockModeType.PESSIMISTIC_WRITE)
    @Query("SELECT r FROM ParkingRecord r WHERE r.id = :id")
    Optional<ParkingRecord> findByIdForUpdate(@Param("id") Long id);
}
